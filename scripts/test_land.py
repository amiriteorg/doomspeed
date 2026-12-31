"""Lands branches in a throwaway repository."""
import pathlib, subprocess, tempfile, unittest

LAND = pathlib.Path(__file__).resolve().parent / "land"
CHECK = 'test ! -e bad && ! { test -e left && test -e right; } && echo x >> "$COUNT"'


class Landing(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.count = pathlib.Path(folder.name) / "count"
        self.repo = pathlib.Path(folder.name) / "repo"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Test")
        self.git("config", "user.email", "test@example.com")
        self.commit("start", "start")

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, check=True, capture_output=True, text=True).stdout

    def commit(self, file, text):
        (self.repo / file).write_text(text)
        self.git("add", file)
        self.git("commit", "-q", "-m", file)

    def branch(self, name, file, text=""):
        self.git("checkout", "-q", "-b", name, "main")
        self.commit(file, text)
        self.git("checkout", "-q", "main")

    def land(self, *args):
        done = subprocess.run([LAND, "--check", CHECK, *args], cwd=self.repo, capture_output=True, text=True, env={"PATH": "/usr/bin:/bin", "COUNT": str(self.count), "HOME": str(self.repo)})
        return done.returncode, done.stdout + done.stderr

    def files(self):
        return set(self.git("ls-tree", "--name-only", "main").split())

    def test_three_good_ones_land_with_one_check(self):
        for name in "abc":
            self.branch(name, name)
        code, _ = self.land("a", "b", "c")
        self.assertEqual((code, self.files()), (0, {"start", "a", "b", "c"}))
        self.assertEqual(self.count.read_text(), "x\n")
        self.assertTrue((self.repo / "c").exists(), "the files are there too")

    def test_the_bad_one_goes_back_and_the_others_land(self):
        for bad in range(3):
            with self.subTest(bad=bad):
                self.setUp()
                for i, name in enumerate("abc"):
                    self.branch(name, "bad" if i == bad else name)
                code, said = self.land("a", "b", "c")
                self.assertEqual((code, self.files()), (1, {"start", *"abc"} - {"abc"[bad]}))
                self.assertIn(f"back    {'abc'[bad]}", said)

    def test_two_that_only_fail_together(self):
        self.branch("l", "left")
        self.branch("r", "right")
        code, said = self.land("l", "r")
        self.assertEqual((code, self.files()), (1, {"start", "left"}))
        self.assertIn("back    r", said)

    def test_a_conflict_goes_back(self):
        self.branch("a", "same", "one")
        self.branch("b", "same", "two")
        code, said = self.land("a", "b")
        self.assertEqual((code, self.files()), (1, {"start", "same"}))
        self.assertIn("back    b: conflicts with main and a", said)

    def test_refusals(self):
        for name in "abcd":
            self.branch(name, name)
        self.assertIn("At most three", self.land(*"abcd")[1])
        (self.repo / "start").write_text("changed")
        self.assertIn("uncommitted", self.land("a")[1])
        self.git("checkout", "-q", "--", "start")
        (self.repo / ".git" / "land.lock").touch()
        self.assertIn("landing already", self.land("a")[1])
        self.assertEqual(self.files(), {"start"})


if __name__ == "__main__":
    unittest.main()
