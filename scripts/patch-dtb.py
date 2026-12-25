#!/usr/bin/env python3
"""修补 UFI001C 的内核设备树 (DTB)，回收 4G 调制解调器独占的保留内存。

背景（见 docs/legacy-packages.md）：
  旧超频包里的 `*v.img`（“释放内存版”）相对普通版只做了一件事——
  把设备树里的 `mpss@86800000` 保留内存（0x5500000 = 85 MiB）和 modem 节点删掉。
  本脚本在新内核（postmarketOS 6.6）的 DTB 上做等价的事：
    1. 删除 reserved-memory 下的 `mpss@*`（85 MiB）和 `mba`（1 MiB，仅 modem 固件认证用）；
    2. 删除根节点下 compatible 含 "qcom,msm8916-mss-pil" 的 remoteproc 节点。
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

TOP_NODE_RE = re.compile(r"^\t[^\t ].*\{\s*$")


def run(cmd):
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout)
        sys.stderr.write(proc.stderr)
        raise SystemExit(f"命令失败 ({proc.returncode}): {' '.join(cmd)}")
    return proc


def block_end(lines, start):
    """返回与 lines[start] 处 '{' 匹配的节点结束行下标（含该行 `};`）。"""
    depth = 0
    for i in range(start, len(lines)):
        depth += lines[i].count("{") - lines[i].count("}")
        if depth == 0:
            return i
        if depth < 0:
            raise SystemExit(f"DTS 花括号不匹配（第 {i + 1} 行）")
    raise SystemExit(f"DTS 节点未闭合（从第 {start + 1} 行开始）")


def node_name(line):
    """从 `\t\tname {` 提取 name。"""
    return line.strip().split("{", 1)[0].strip()


def delete_spans(lines, spans):
    """按 [start, end] 区间（升序、互不重叠）删除行。"""
    for start, end in sorted(spans, reverse=True):
        del lines[start:end + 1]


def find_top_blocks(lines):
    """列出根节点下所有一级子节点的 (start, end, name)。"""
    out = []
    i = 0
    while i < len(lines):
        if TOP_NODE_RE.match(lines[i]):
            end = block_end(lines, i)
            out.append((i, end, node_name(lines[i])))
            i = end + 1
        else:
            i += 1
    return out


def patch_free_mpss(dts_text):
    lines = dts_text.splitlines(keepends=True)
    removed = []

    # 1) reserved-memory 里删 mpss@* 与 mba
    rm = [b for b in find_top_blocks(lines) if b[2] == "reserved-memory"]
    if len(rm) != 1:
        raise SystemExit(f"未找到唯一的 reserved-memory 节点（找到 {len(rm)} 个）")
    rm_start, rm_end, _ = rm[0]
    child_re = re.compile(r"^\t\t[^\t ].*\{\s*$")
    spans = []
    i = rm_start + 1
    while i < rm_end:
        if child_re.match(lines[i]):
            end = block_end(lines, i)
            name = node_name(lines[i])
            if name.startswith("mpss@") or name == "mba":
                spans.append((i, end, name))
            i = end + 1
        else:
            i += 1
    if not any(s[2].startswith("mpss@") for s in spans):
        raise SystemExit("reserved-memory 里没找到 mpss@* 节点，DTB 版本可能已变化")
    delete_spans(lines, [(s[0], s[1]) for s in spans])
    removed += [s[2] for s in spans]

    # 2) 删 modem remoteproc（qcom,msm8916-mss-pil）
    mss = []
    for start, end, name in find_top_blocks(lines):
        if "qcom,msm8916-mss-pil" in "".join(lines[start:end + 1]):
            mss.append((start, end, name))
    if len(mss) != 1:
        raise SystemExit(f"应找到 1 个 mss-pil remoteproc 节点，实际 {len(mss)} 个: {mss}")
    delete_spans(lines, [(s[0], s[1]) for s in mss])
    removed += [m[2] for m in mss]

    return "".join(lines), removed


def patch_free_mpss_verify(dts_text):
    if "mpss@86800000" in dts_text:
        raise SystemExit("校验失败: mpss@86800000 仍存在")
    if "qcom,msm8916-mss-pil" in dts_text:
        raise SystemExit("校验失败: mss-pil remoteproc 仍存在")
    if "qcom,wcnss" not in dts_text:
        raise SystemExit("校验失败: wcnss 节点丢失（WiFi 会被破坏），已中止")
    if "qcom,smem" not in dts_text:
        raise SystemExit("校验失败: smem 丢失，已中止")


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
