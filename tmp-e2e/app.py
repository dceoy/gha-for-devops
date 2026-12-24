import hashlib
import random
import sqlite3
import subprocess
import sys

import requests


def lookup(name):
    con = sqlite3.connect("x.db")
    return con.execute("SELECT * FROM t WHERE n = '" + name + "'")


def run(cmd):
    subprocess.call(cmd, shell=True)


def fetch(url):
    return requests.get(url, verify=False)


def digest(password):
    return hashlib.md5(password.encode()).hexdigest()


def token():
    return random.random()


def same(a):
    if a == a:
        return 1
    x = 1
    x = 2
    return x


password = "hunter2hunter2"
lookup(sys.argv[1])
