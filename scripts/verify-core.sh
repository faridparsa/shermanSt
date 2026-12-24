#!/bin/zsh
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
SCRATCH_ARGS=()
if [[ -n "${SHERMANST_SCRATCH_PATH:-}" ]]; then
  SCRATCH_ARGS+=(--scratch-path "$SHERMANST_SCRATCH_PATH")
fi
swift run "${SCRATCH_ARGS[@]+"${SCRATCH_ARGS[@]}"}" ShermanStCoreChecks

# Audit Windows embedded C# for PowerShell 5.1 / C# 5 compatibility
python3 - <<'PY'
import re, shutil, subprocess, tempfile, os

with open("Sources/ShermanStApp/Services/WindowsGuestAgentScript.swift", "r", encoding="utf-8") as fh:
    src = fh.read()

assert "NativeWin32.Hotkey(new string[]" not in src, "Found invalid NativeWin32.Hotkey(new string[]) call"
m = re.search(r"\$CSharpSource = @'\n(.*?)\n'@", src, re.S)
assert m, "Missing $CSharpSource block in WindowsGuestAgentScript.swift"
cs = m.group(1)

forbidden = [
    ("null_conditional", re.compile(r"\?\.|\?\[")),
    ("interpolated_string", re.compile(r'\$\"')),
    ("nameof", re.compile(r"\bnameof\s*\(")),
    ("using_static", re.compile(r"\busing\s+static\b")),
    ("expr_bodied_member", re.compile(r"\b(?:public|private|internal|protected|override|static)\b[^;\n{]*=>")),
    ("auto_prop_init", re.compile(r"\{\s*get\s*;\s*(?:set\s*;)?\s*\}\s*=")),
]
for name, pat in forbidden:
    hit = pat.search(cs)
    assert hit is None, f"Forbidden C# 6+ syntax ({name}) in WindowsGuestAgentScript.swift: {hit.group(0)}"

cs_compiler = shutil.which("mcs") or shutil.which("csc")
if cs_compiler:
    with tempfile.NamedTemporaryFile("w", suffix=".cs", delete=False) as tf:
        tf.write(cs)
        cs_path = tf.name
    try:
        r = subprocess.run(
            [cs_compiler, "-target:library", "-out:" + cs_path + ".dll",
             "-r:System.Drawing.dll", "-r:System.Windows.Forms.dll", "-r:System.Web.Extensions.dll", cs_path],
            capture_output=True, text=True, timeout=30
        )
        assert r.returncode == 0, f"C# syntax check failed: {r.stderr}\n{r.stdout}"
    finally:
        for p in (cs_path, cs_path + ".dll"):
            if os.path.exists(p):
                os.unlink(p)
print("PASS: WindowsGuestAgentScript C# 5 audit passed")
PY
