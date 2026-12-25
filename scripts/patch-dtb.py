#!/usr/bin/env python3
"""修补 UFI001C 的内核设备树 (DTB)，支持两个独立操作。

一、free-mpss：回收 4G 调制解调器独占的保留内存

背景（见 docs/legacy-packages.md）：
  旧超频包里的 `*v.img`（“释放内存版”）相对普通版只做了一件事——
  把设备树里的 `mpss@86800000` 保留内存（0x5500000 = 85 MiB）和 modem 节点删掉。
  本脚本在新内核（postmarketOS 6.6）的 DTB 上做等价的事：
    1. 删除 reserved-memory 下的 `mpss@*`（85 MiB）和 `mba`（1 MiB，仅 modem 固件认证用）；
    2. 删除 compatible 含 "qcom,msm8916-mss-pil" 的 remoteproc 节点
       （6.6 里它挂在 `soc@0` 下面：`soc@0/remoteproc@4080000`，不能误删整个 `soc@0`）。
  wcnss（WiFi）/ venus / smem / tz 等保留内存不动，所以 WiFi、USB、SSH 照常工作，
  代价是 4G 调制解调器（LTE 上网、短信）不可用。

二、oc-14：CPU 超频到 1.4016 GHz（DTB-only 实验版，不重编内核、不调压）

  6.6 主线内核的 a53pll 驱动在 DTB 的 a53pll 节点没有 operating-points-v2 时，
  回退到静态频率表：998.4 / 1094.4 / 1152 / 1209.6 / 1248 / 1363.2 / 1401.6 MHz
  （全部是 19.2 MHz 的整数倍）。当前 DTB 的 CPU OPP 表最高只暴露到 998.4 MHz，
  所以 cpufreq 不会去用 PLL 表里已有的更高档位。
  本操作在 `opp-table-cpu` 下追加 1094.4 / 1152 / 1209.6 / 1248 / 1363.2 / 1401.6 MHz
  六个 OPP 节点（不加 opp-microvolt），把上限提到 1.4016 GHz。
  注意：没有提高 VDD_APC 电压，超出芯片稳定裕度时可能不稳定/挂死，属实验性选项；
  回退只需重刷原 boot.bin。

用法：
    patch-dtb.py free-mpss <path/to/msm8916-thwc-ufi001c.dtb>
    patch-dtb.py oc-14    <path/to/msm8916-thwc-ufi001c.dtb>

依赖：device-tree-compiler（dtc，上游 install_deps.sh 已安装）。
任何一步不符合预期都会以非 0 退出，避免悄悄产出半成品镜像。
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile

# 节点起始行：`\t...\tname {`（dtc 反编译输出里节点以 tab 缩进，属性行以 `;` 结尾）
NODE_OPEN_RE = re.compile(r"^(\t*)([^\t ].*?)\s*\{\s*$")
MSS_PIL = "qcom,msm8916-mss-pil"

# 6.6 a53pll 静态频率表中 >= 1 GHz 且当前 CPU OPP 未暴露的档位（Hz）。
# 全部可被 19.2 MHz 整数分频（l = 57/60/63/65/71/73），cpufreq 请求时 PLL 能精确锁定。
OC14_OPP_HZ = (
    1094400000,
    1152000000,
    1209600000,
    1248000000,
    1363200000,
    1401600000,
)


def run(cmd):
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout)
        sys.stderr.write(proc.stderr)
        raise SystemExit(f"命令失败 ({proc.returncode}): {' '.join(cmd)}")
    return proc


def line_depth(line):
    return len(line) - len(line.lstrip("\t"))


def brace_delta(line):
    """统计一行里花括号净增量（忽略字符串字面量中的括号）。"""
    delta = 0
    in_str = False
    esc = False
    for ch in line:
        if in_str:
            if esc:
                esc = False
            elif ch == "\\":
                esc = True
            elif ch == '"':
                in_str = False
        else:
            if ch == '"':
                in_str = True
            elif ch == "{":
                delta += 1
            elif ch == "}":
                delta -= 1
    return delta


def block_end(lines, start):
    """返回与 lines[start] 处 '{' 匹配的节点结束行下标（含该行 `};`）。"""
    depth = 0
    for i in range(start, len(lines)):
        depth += brace_delta(lines[i])
        if depth == 0:
            return i
        if depth < 0:
            raise SystemExit(f"DTS 花括号不匹配（第 {i + 1} 行）")
    raise SystemExit(f"DTS 节点未闭合（从第 {start + 1} 行开始）")


class Node:
    __slots__ = ("start", "end", "depth", "name")

    def __init__(self, start, end, depth, name):
        self.start = start
        self.end = end
        self.depth = depth
        self.name = name


def parse_nodes(lines):
    """扫描所有节点（任意深度），返回 Node 列表（按起始行升序）。"""
    nodes = []
    for i, line in enumerate(lines):
        m = NODE_OPEN_RE.match(line)
        if not m:
            continue
        depth = len(m.group(1))
        name = m.group(2).strip()
        nodes.append(Node(i, block_end(lines, i), depth, name))
    return nodes


def direct_prop_lines(lines, node):
    """节点自身的直接属性行（深度 = 节点深度 + 1，且不是子节点）。"""
    out = []
    for j in range(node.start + 1, node.end):
        line = lines[j]
        if line_depth(line) != node.depth + 1:
            continue
        if NODE_OPEN_RE.match(line):
            continue
        out.append(line.strip())
    return out


def has_compatible(lines, node, token):
    for prop in direct_prop_lines(lines, node):
        if prop.startswith("compatible") and token in prop:
            return True
    return False


def delete_spans(lines, spans):
    """按 [start, end] 区间删除行（要求互不重叠，内部按降序处理）。"""
    ordered = sorted(spans, key=lambda s: s[0])
    for a, b in zip(ordered, ordered[1:]):
        if b[0] <= a[1]:
            raise SystemExit(f"待删除节点区间重叠: {a[:3]} 与 {b[:3]}")
    for start, end, *_ in reversed(ordered):
        del lines[start:end + 1]


def patch_free_mpss(dts_text):
    lines = dts_text.splitlines(keepends=True)
    nodes = parse_nodes(lines)
    spans = []
    removed = []

    # 1) reserved-memory 里删 mpss@* 与 mba（只删它的直接子节点）
    rm = [n for n in nodes if n.name == "reserved-memory"]
    if len(rm) != 1:
        raise SystemExit(f"未找到唯一的 reserved-memory 节点（找到 {len(rm)} 个）")
    rm_node = rm[0]
    for n in nodes:
        if n.depth != rm_node.depth + 1 or not (rm_node.start < n.start < rm_node.end):
            continue
        if n.name.startswith("mpss@") or n.name == "mba":
            spans.append((n.start, n.end, n.name))
            removed.append(n.name)
    if not any(name.startswith("mpss@") for name in removed):
        raise SystemExit("reserved-memory 里没找到 mpss@* 节点，DTB 版本可能已变化")

    # 2) 删 modem remoteproc（compatible 含 qcom,msm8916-mss-pil 的那个节点，任意深度）
    mss = [n for n in nodes if has_compatible(lines, n, f'"{MSS_PIL}"')]
    if len(mss) != 1:
        raise SystemExit(
            f"应找到 1 个 compatible={MSS_PIL} 的节点，实际 {len(mss)} 个: "
            f"{[(n.name, n.depth) for n in mss]}"
        )
    spans.append((mss[0].start, mss[0].end, mss[0].name))
    removed.append(mss[0].name)

    delete_spans(lines, spans)
    return "".join(lines), removed


def patch_free_mpss_verify(dts_text):
    def fail(msg):
        raise SystemExit(f"校验失败: {msg}")

    if "mpss@86800000" in dts_text:
        fail("mpss@86800000 仍存在")
    if MSS_PIL in dts_text:
        fail("mss-pil remoteproc 仍存在")
    if re.search(r"^\t+mba\s*\{", dts_text, re.M):
        fail("reserved-memory/mba 仍存在")
    if 'compatible = "qcom,wcnss"' not in dts_text:
        fail("wcnss 节点丢失（WiFi 会被破坏），已中止")
    if 'compatible = "qcom,smem"' not in dts_text:
        fail("smem 丢失，已中止")
    if "qcom,pronto-v2-pil" not in dts_text:
        fail("wcnss remoteproc (pronto) 丢失，已中止")
    if "soc@0 {" not in dts_text:
        fail("soc@0 节点丢失（误删了整棵外设树），已中止")
    if not re.search(r"^\t+wcnss\s*\{", dts_text, re.M):
        fail("reserved-memory/wcnss 丢失，已中止")
    if not re.search(r"^\t+venus\s*\{", dts_text, re.M):
        fail("reserved-memory/venus 丢失，已中止")


def find_cpu_opp_table(lines, nodes):
    """定位 CPU OPP 表节点：直接子节点里同时有 opp-200000000 与 opp-998400000 的那个。"""
    found = []
    for n in nodes:
        kids = {
            k.name: k
            for k in nodes
            if k.depth == n.depth + 1 and n.start < k.start < n.end
        }
        if "opp-200000000" in kids and "opp-998400000" in kids:
            found.append((n, kids))
    if len(found) != 1:
        raise SystemExit(
            f"应找到 1 个 CPU OPP 表节点（含 opp-200000000 与 opp-998400000），实际 {len(found)} 个"
        )
    return found[0]


def patch_oc14(dts_text):
    lines = dts_text.splitlines(keepends=True)
    nodes = parse_nodes(lines)
    table, kids = find_cpu_opp_table(lines, nodes)

    to_add = [hz for hz in OC14_OPP_HZ if f"opp-{hz}" not in kids]
    if not to_add:
        return "".join(lines), []

    # 确保插入点前一行有换行符（dtc 输出通常有；防御性处理）
    if not lines[table.end - 1].endswith("\n"):
        lines[table.end - 1] += "\n"

    child_indent = "\t" * (table.depth + 1)
    prop_indent = "\t" * (table.depth + 2)
    block = []
    for hz in to_add:
        block.append(f"{child_indent}opp-{hz} {{\n")
        block.append(f"{prop_indent}opp-hz = /bits/ 64 <{hz}>;\n")
        block.append(f"{child_indent}}};\n")

    # 插在 `opp-table-cpu` 的结束行（`};`）之前
    lines[table.end:table.end] = block
    return "".join(lines), to_add


def patch_oc14_verify(dts_text):
    def fail(msg):
        raise SystemExit(f"校验失败: {msg}")

    lines = dts_text.splitlines(keepends=True)
    nodes = parse_nodes(lines)
    try:
        _, kids = find_cpu_opp_table(lines, nodes)
    except SystemExit as exc:
        fail(str(exc))

    for hz in (200000000, 998400000) + OC14_OPP_HZ:
        node = kids.get(f"opp-{hz}")
        if node is None:
            fail(f"CPU OPP 表缺少 opp-{hz}")
        props = [p.strip() for p in direct_prop_lines(lines, node)]
        opp_line = next((p for p in props if p.startswith("opp-hz")), None)
        if opp_line is None:
            fail(f"opp-{hz} 缺少 opp-hz 属性: {props}")
        # dtc 反编译 64 位属性可能输出成两个 32 位 cell（<0x00 0xbebc200>）或 /bits/ 64 单值，
        # 这里按大端把 cell 拼成整数再比较
        mm = re.search(r"<([^>]+)>", opp_line)
        try:
            cells = re.findall(r"0x[0-9a-fA-F]+|\d+", mm.group(1)) if mm else []
            val = 0
            for cell in cells:
                val = (val << 32) | int(cell, 0)
            val = val if cells else None
        except ValueError:
            val = None
        if val != hz:
            fail(f"opp-{hz} 的 opp-hz 不匹配: {opp_line}")
        if any(p.startswith("opp-microvolt") for p in props):
            fail(f"opp-{hz} 不应包含电压属性（本实验版不调压）")
    if "opp-microvolt" in dts_text:
        fail("DTB 中出现了 opp-microvolt（不应由本脚本引入）")
    if "a53pll" not in dts_text:
        fail("a53pll 相关节点丢失，已中止")


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("free-mpss", "oc-14"):
        raise SystemExit(__doc__)

    mode = sys.argv[1]
    dtb = sys.argv[2]
    if not os.path.isfile(dtb):
        raise SystemExit(f"找不到 DTB: {dtb}")
    if shutil.which("dtc") is None:
        raise SystemExit("缺少 dtc（请安装 device-tree-compiler）")

    old_size = os.path.getsize(dtb)
    with tempfile.TemporaryDirectory() as td:
        in_dts = os.path.join(td, "in.dts")
        run(["dtc", "-q", "-I", "dtb", "-O", "dts", "-o", in_dts, dtb])

        if mode == "free-mpss":
            patched_text, removed = patch_free_mpss(open(in_dts, encoding="utf-8").read())
            patch_free_mpss_verify(patched_text)
        else:
            patched_text, removed = patch_oc14(open(in_dts, encoding="utf-8").read())
            patch_oc14_verify(patched_text)

        out_dts = os.path.join(td, "out.dts")
        with open(out_dts, "w", encoding="utf-8", newline="\n") as f:
            f.write(patched_text)
        out_dtb = os.path.join(td, "out.dtb")
        run(["dtc", "-q", "-I", "dts", "-O", "dtb", "-o", out_dtb, out_dts])

        # 重新反编译编译后的二进制再校验一遍，确保产物本身正确
        check_dts = os.path.join(td, "check.dts")
        run(["dtc", "-q", "-I", "dtb", "-O", "dts", "-o", check_dts, out_dtb])
        check_text = open(check_dts, encoding="utf-8").read()
        if mode == "free-mpss":
            patch_free_mpss_verify(check_text)
        else:
            patch_oc14_verify(check_text)

        new_tmp = dtb + ".new"
        shutil.copyfile(out_dtb, new_tmp)
        os.replace(new_tmp, dtb)

    new_size = os.path.getsize(dtb)
    if mode == "free-mpss":
        print(f"    已删除 DTB 节点: {', '.join(removed)}")
        print(f"    DTB 已更新: {dtb} ({old_size} -> {new_size} 字节)")
        print("    预计释放保留内存: mpss 85 MiB + mba 1 MiB = 86 MiB（4G 调制解调器不可用）")
    else:
        added = ", ".join(f"{hz // 1000} kHz" for hz in removed) or "（无，已存在）"
        print(f"    已追加 CPU OPP 节点: {added}")
        print(f"    DTB 已更新: {dtb} ({old_size} -> {new_size} 字节)")
        print("    CPU 上限: 1401.6 MHz（复用 6.6 a53pll 静态表，仅 DTB、不调压，实验性）")


if __name__ == "__main__":
    main()
