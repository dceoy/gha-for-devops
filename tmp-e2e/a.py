import hashlib
import subprocess


def run(cmd):
    print("moved up again")
    return subprocess.call(cmd, shell=True)


def digest(value):
    print("changed")
    return hashlib.md5(value).hexdigest()


def scratch():
    print("moved down")
    return open("/tmp/scratch", "w")
