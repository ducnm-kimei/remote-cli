#!/usr/bin/env python3
"""Chọn model opencode cho một task: GLM cho việc khó, DeepSeek cho việc thường.

Dùng: oc-model.py <file đặc tả> [vòng sửa]
In ra: <model><TAB><lý do>

Thứ tự ưu tiên (biến OC_MODEL được lib.sh xét trước, không qua script này):
1. `model:` trong front matter đặc tả: glm | deepseek | <provider/model>.
2. Từ vòng sửa thứ 2: GLM.
3. Chấm điểm đặc tả; từ 2 điểm trở lên: GLM, còn lại: DeepSeek.
"""
import os
import re
import sys

HEAVY = os.environ.get("OC_MODEL_HEAVY", "opencode-go/glm-5.4")
LIGHT = os.environ.get("OC_MODEL_LIGHT", "opencode-go/deepseek-v4.1-flash")

# Chỗ sai là gây hại thật (cấp quyền nhầm, mất dữ liệu, đứt kết nối, tranh chấp).
RISK = {
    "quyền/bảo mật": r"tự duyệt|duyệt quyền|yêu cầu quyền|permission|bảo mật|xác thực|mật khẩu|host key|secret|token xác",
    "kết nối": r"\bssh\b|kết nối lại|nối lại|reconnect|keepalive|mất kết nối",
    "đồng thời": r"đồng thời|\brace\b|tranh chấp|deadlock|\block\b|khoá db|snapshot cũ",
    "dữ liệu": r"migration|xoá dữ liệu|xoá vĩnh viễn|schema|khởi động lại bridge|lưu bền",
}


def front_matter(text):
    match = re.match(r"^---\n(.*?)\n---\n", text, re.S)
    if not match:
        return {}, text
    fields = {}
    for line in match.group(1).splitlines():
        key, _, value = line.partition(":")
        fields[key.strip()] = value.strip().strip('"')
    return fields, text[match.end():]


def section(body, heading):
    """Nội dung các mục `## <heading>...` (kể cả mục con ###)."""
    parts = re.split(r"(?m)^## ", body)
    return "\n".join(part.split("\n", 1)[-1] for part in parts if part.startswith(heading))


def choose(text, fix_round=0):
    fields, body = front_matter(text)
    wanted = fields.get("model", "")
    if wanted:
        if wanted.startswith("xingchi/"):
            raise SystemExit("đặc tả chọn provider xingchi, workflow không dùng nữa")
        model = {"glm": HEAVY, "deepseek": LIGHT}.get(wanted, wanted)
        return model, "đặc tả chỉ định model: " + wanted
    if fix_round >= 2:
        return HEAVY, "vòng sửa %d" % fix_round

    # Mục "Ngoài phạm vi" và phần hiện trạng không nói lên độ khó của việc phải làm.
    work = body.split("\n## Ngoài phạm vi")[0]
    score, reasons = 0, []

    scope = re.findall(r"`([^`]+)`", section(body, "Phạm vi"))
    areas = {path.split("/")[0] for path in scope} & {"app", "bridge"}
    if len(areas) > 1:
        score, reasons = score + 1, reasons + ["sửa cả app lẫn bridge"]

    risks = [name for name, pattern in RISK.items() if re.search(pattern, work, re.I)]
    if risks:
        score += min(len(risks), 2)
        reasons.append("rủi ro " + ", ".join(risks))

    items = len(re.findall(r"(?m)^\s*(?:\d+\.|-) ", section(body, "Yêu cầu") + "\n" +
                           section(body, "Tiêu chí")))
    if items >= 12:
        score, reasons = score + 1, reasons + ["%d yêu cầu/tiêu chí" % items]

    detail = "%d điểm" % score + (": " + "; ".join(reasons) if reasons else "")
    return (HEAVY if score >= 2 else LIGHT), detail


if __name__ == "__main__":
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    with open(sys.argv[1], encoding="utf-8") as stream:
        print("%s\t%s" % choose(stream.read(), int(sys.argv[2]) if len(sys.argv) > 2 else 0))
