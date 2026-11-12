"""FolaSpec command discovery, source lifetime, output, and exit status."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

fola = str(Path(sys.argv[1]).resolve())


def run(cwd, *args, color=False):
    env = os.environ.copy()
    if color:
        env.pop("NO_COLOR", None)
    else:
        env["NO_COLOR"] = "1"
    return subprocess.run([fola, "spec", *args], cwd=cwd, env=env,
                          capture_output=True, text=True)


with tempfile.TemporaryDirectory(prefix="folaspec-") as temp:
    root = Path(temp)
    (root / "spec" / "nested").mkdir(parents=True)
    (root / "spec" / "a_spec.fola").write_text('''
require "folaspec"
x = 42
describe "first file" do
  let(:answer) { x }
  it("captures file locals") { expect(answer).to eq(42) }
end
''')
    (root / "spec" / "nested" / "b_spec.fola").write_text('''
x = 7
describe "second file" do
  it("retains separate locals") { expect(x).to eq(7) }
end
''')
    (root / "spec" / "ignored.fola").write_text('raise "not a spec"')
    result = run(root)
    assert result.returncode == 0, result.stderr
    assert "2 examples, 0 failures" in result.stdout, result.stdout
    assert "\x1b[" not in result.stdout
    result = run(root, "spec", "spec/a_spec.fola", color=True)
    assert result.returncode == 0, result.stderr
    assert "2 examples, 0 failures" in result.stdout, result.stdout
    assert "\x1b[32m" in result.stdout
    result = run(root, "--no-color", color=True)
    assert "\x1b[" not in result.stdout
    assert result.returncode == 0
    (root / "failure.fola").write_text('''
describe "failure" do
  after { puts "cleanup" }
  it("fails") { expect(1).to eq(2) }
  it("continues") { expect(2).to eq(2) }
end
''')
    result = run(root, "failure.fola", color=True)
    assert result.returncode == 1, (result.returncode, result.stderr)
    assert "2 examples, 1 failures" in result.stdout, result.stdout
    assert "PASS continues" in result.stdout
    assert "\x1b[31m" in result.stdout
    assert result.stdout.count("cleanup") == 2
    (root / "bad.fola").write_text('describe "broken" do\n')
    result = run(root, "bad.fola")
    assert result.returncode != 0
    assert "bad.fola" in result.stderr
    result = run(root, "missing.fola")
    assert result.returncode != 0
    (root / "direct.fola").write_text('''
require "folaspec"
describe "direct" do
  it("runs") { expect(1 + 1).to eq(2) }
end
puts FolaSpec.run
''')
    result = subprocess.run([fola, "run", "direct.fola"], cwd=root,
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    assert result.stdout.endswith("1 examples, 0 failures\ntrue\n"), result.stdout
    result = run(root, "--help")
    assert result.returncode == 0
    assert "Usage: fola spec" in result.stdout
    (root / "covered.fola").write_text("""class Covered
  def value(flag)
    if flag
      42
    else
      99
    end
  end
  def unused
    123
  end
end
""")
    (root / "spec" / "coverage_spec.fola").write_text('''
require "covered"
describe "coverage" do
  it "tracks source methods" do
    expect(Covered.new.value(true)).to eq(42)
    expect { raise "boom" }.to raise_error(RuntimeError, "boom")
  end
end
''')
    result = run(root, "--coverage", "spec/coverage_spec.fola")
    assert result.returncode == 0, (result.stdout, result.stderr)
    assert "1 examples, 0 failures" in result.stdout
    assert "Coverage:" in result.stdout
    lines = {}
    for line in result.stdout.splitlines():
        if "covered.fola:" in line:
            path, number, hits = line.strip().rsplit(":", 2)
            lines[int(number)] = int(hits)
    assert list(lines) == sorted(lines), lines
    assert lines[4] > 0, (lines, result.stdout)
    assert lines[6] == 0, (lines, result.stdout)
    assert lines[10] == 0, (lines, result.stdout)
    result = run(root, "spec/coverage_spec.fola")
    assert result.returncode == 0, result.stderr
    assert "Coverage" not in result.stdout
    result = run(root, "--coverage", "failure.fola")
    assert result.returncode == 1
    assert "Coverage:" in result.stdout
    (root / "empty").mkdir()
    result = run(root / "empty", "--coverage")
    assert result.returncode == 0, result.stderr
    assert "0 examples, 0 failures" in result.stdout
    assert "Coverage: 0/0 lines (100.0%)" in result.stdout
print("FolaSpec CLI tests passed")
