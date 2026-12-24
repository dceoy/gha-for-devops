import hashlib
import subprocess


def scratch():
    return open("/tmp/scratch", "w")


def digest(value):
    return hashlib.md5(value).hexdigest()


def run(cmd):
    """Moved below."""
    print(cmd)
    return subprocess.call(cmd, shell=True)
