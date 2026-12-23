"""Checks of the "Fn keys" step logic. Usage: fnkeys.py KEY_TEST_PY SCRATCH_FILE"""
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("key_test", sys.argv[1])
kt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(kt)


def press(test, *names, release=None):
    """Press keys in order and release them in reverse, or only those in release."""
    for name in names:
        test.key(name, True)
    for name in reversed(names) if release is None else release:
        test.key(name, False)


# F2 was kept by an earlier test; pressing it again without a modifier
# must drop it.
test = kt.FnTest({"f2": "M-p"})
press(test, "leftmeta", "leftshift", "s")
assert test.again and test.kept["f1"] == "MS-s"
press(test, "leftmeta", "leftshift", "s")            # the second press
assert test.index == 2 and not test.again

press(test, "brightnessup")                          # no modifier: nothing to keep
assert test.status["f2"] == "works" and "f2" not in test.kept
test.skip()                                          # skip the second press
assert test.index == 3

press(test, "leftmeta", "p", release=["p"])          # Win is never released
assert test.kept["f3"] == "M-p"
press(test, "p")
assert test.index == 4

press(test, "leftmeta")                              # a modifier alone
assert not test.again
test.skip()
assert test.status["f4"] == "none"
while not test.done:
    test.skip()

# keycodes.txt: the fnkey_ lines are replaced as a whole, and survive a new
# key test, which rewrites the other lines.
path = sys.argv[2]
kt.write_fnkeys(path, test.kept)
assert kt.read_fnkeys(path) == {"f1": "MS-s", "f3": "M-p"}
kt.write_fnkeys(path, {"f6": "A-tab"})
assert kt.read_fnkeys(path) == {"f6": "A-tab"}
kt.write_keycodes(path, [("Ctrl", "ctrl", [])])      # a new key test keeps them
assert kt.read_fnkeys(path) == {"f6": "A-tab"}
assert kt.chord_text("MS-s") == "Win+Shift+S"
