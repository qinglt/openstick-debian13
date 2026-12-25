#!/usr/bin/env python3
"""修补 UFI001C 的内核设备树 (DTB)，回收 4G 调制解调器独占的保留内存。

背景（见 docs/legacy-packages.md）：
  旧超频包里的 `*v.img`（“释放内存版”）相对普通版只做了一件事——
  把设备树里的 `mpss@86800000` 保留内存（0x5500000 = 85 MiB）和 modem 节点删掉。
  本脚本在新内核（postmarketOS 6.6）的 DTB 上做等价的事：
    1. 删除 reserved-memory 下的 `mpss@*`（85 MiB）和 `mba`（1 MiB，仅 modem 固件认证用）；
    2. 删除 compatible 含 "qcom,msm8916-mss-pil" 的 remoteproc 节点
       （6.6 里它挂在 `soc@0` 下面：`soc@0/remoteproc@4080000`，不能误删整个 `soc@0`）。
  wcnss（WiFi）/ venus / smem / tz 等保留内存不动，所以 WiFi、USB、SSH 照常工作，
  代价是 4G 调制解调器（LTE 上网、短信）不可用。

用法：
    patch-dtb.py free-mpss <path/to/msm8916-thwc-ufi001c.dtb>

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


def main():
    if len(sys.argv) != 3 or sys.argv[1] != "free-mpss":
        raise SystemExit(__doc__)

    dtb = sys.argv[2]
    if not os.path.isfile(dtb):
        raise SystemExit(f"找不到 DTB: {dtb}")
    if shutil.which("dtc") is None:
        raise SystemExit("缺少 dtc（请安装 device-tree-compiler）")

    old_size = os.path.getsize(dtb)
    with tempfile.TemporaryDirectory() as td:
        in_dts = os.path.join(td, "in.dts")
        run(["dtc", "-q", "-I", "dtb", "-O", "dts", "-o", in_dts, dtb])

        patched_text, removed = patch_free_mpss(open(in_dts, encoding="utf-8").read())
        patch_free_mpss_verify(patched_text)

        out_dts = os.path.join(td, "out.dts")
        with open(out_dts, "w", encoding="utf-8", newline="\n") as f:
            f.write(patched_text)
        out_dtb = os.path.join(td, "out.dtb")
        run(["dtc", "-q", "-I", "dts", "-O", "dtb", "-o", out_dtb, out_dts])

        # 重新反编译编译后的二进制再校验一遍，确保产物本身正确
        check_dts = os.path.join(td, "check.dts")
        run(["dtc", "-q", "-I", "dtb", "-O", "dts", "-o", check_dts, out_dtb])
        patch_free_mpss_verify(open(check_dts, encoding="utf-8").read())

        new_tmp = dtb + ".new"
        shutil.copyfile(out_dtb, new_tmp)
        os.replace(new_tmp, dtb)

    new_size = os.path.getsize(dtb)
    print(f"    已删除 DTB 节点: {', '.join(removed)}")
    print(f"    DTB 已更新: {dtb} ({old_size} -> {new_size} 字节)")
    print("    预计释放保留内存: mpss 85 MiB + mba 1 MiB = 86 MiB（4G 调制解调器不可用）")


if __name__ == "__main__":
    main()
