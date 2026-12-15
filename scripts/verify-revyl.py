"""Run a single authorized Calculator test on a dedicated, empty Revyl Mac."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def run(*args, timeout=65):
    return subprocess.run(args, cwd=ROOT, capture_output=True, check=True,
                          text=True, timeout=timeout).stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("session", help="Running disposable Revyl Mac ID")
    parser.add_argument("--guest-dir", default=".", help="Guest folder containing Cloudglide.app")
    parser.add_argument("--share-test-screen", required=True, action="store_true",
                        help="Send two clean guest screenshots through the host's Codex subscription")
    args = parser.parse_args()

    def guest(operation, *params):
        return run("revyl", "computer", operation, args.session, "--intent",
                   "Verify a single digit on a dedicated Cloudglide test Mac", *params)

    def check_screen(expected):
        tree = json.loads(guest("ax", "--json"))
        require(tree["app"] == tree["window"] == "Calculator" and not tree["truncated"],
                "Focus Calculator on the test desktop first.")
        nodes = tree["elements"]
        require([e["name"] for e in nodes if e["role"] == "text"] == [expected],
                f"Expected Calculator to display only {expected}.")
        targets = [e for e in nodes if e["role"] == "button" and e["name"] == "7"]
        require(len(targets) == 1 and "AXPress" in targets[0]["actions"], "Unexpected keypad.")
        return targets[0]

    with tempfile.TemporaryDirectory(prefix="cloudglide-revyl-") as directory:
        folder = Path(directory)
        probe = folder / "decision"
        release = ROOT / ".build/release"
        run("swiftc", "-parse-as-library", "-swift-version", "6", "-I", release, "-F", release,
            "-Xlinker", "-rpath", "-Xlinker", release, "scripts/RevylDecision.swift",
            release / "CloudglideCore.o", release / "CloudglideProviders.o",
            "-lsqlite3", "-framework", "CTranscribe", "-o", probe)

        def decide(question, expected):
            png, jpg = folder / "screen.png", folder / "screen.jpg"
            guest("screenshot", "--out", png)
            check_screen(expected)
            size = run("sips", "-g", "pixelWidth", "-g", "pixelHeight", png)
            require(re.findall(r"pixel\w+: (\d+)", size) == ["1280", "800"], "Unexpected resolution.")
            run("sips", "-s", "format", "jpeg", png, "--out", jpg)
            start = time.monotonic()
            decision = json.loads(run(probe, jpg, question))
            print(f"Provider {time.monotonic() - start:.3f}s", decision.get("usage"))
            return decision

        check_screen("0")
        speech = guest("exec", "--cwd", args.guest_dir, "--timeout", "55s", "--", "/bin/zsh", "-c",
                       """set -e
                       dir=$(mktemp -d)
                       trap 'rm -f "$dir/test.aiff"; rmdir "$dir"' EXIT
                       say -v Samantha -o "$dir/test.aiff" 'Click the number seven in Calculator'
                       ./Cloudglide.app/Contents/MacOS/Cloudglide voice-test "$dir/test.aiff"
                       """)
        clips = re.findall(r"(?m)^[\d.]+ ms (.+)$", speech)
        require(len(clips) == 6 and len(set(clips)) == 1 and
                re.fullmatch(r"click the number (7|seven) in calculator[.]?", clips[0], re.I),
                "Unexpected or inconsistent Cohere transcript.")
        print("Cohere:", clips[0])
        decision = decide(clips[0], "0")
        actions = decision["actions"]
        require(len(actions) == 1 and actions[0]["kind"] == "click" and
                not actions[0].get("modifiers"), "Expected one unmodified click.")
        x, y = actions[0]["x"], actions[0]["y"]
        button = check_screen("0")
        for coord, axis, dimension in [(x, "x", "width"), (y, "y", "height")]:
            require(button[axis] < coord < button[axis] + button[dimension], "Click missed target.")
        # Use the freshly checked reference. Revyl rejects stale references after input.
        print(f"Validated ({x}, {y}) against the current AX button. Dispatching once.")
        guest("click", button["ref"])
        check_screen("7")
        result = decide("¿Qué número muestra la calculadora? Solo responde con el número.", "7")
        require(not result["actions"] and result["spokenReply"].strip() == "7",
                "Could not independently verify the display.")
        print("PASS: Calculator changed from 0 to 7. Both AX and vision verified the result.")


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as error:
        raise SystemExit(f"{error.cmd[0]} failed. Inspect the guest before retrying. {error.stderr[:220]}")
