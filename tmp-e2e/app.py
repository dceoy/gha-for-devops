import hashlib
import subprocess

import requests


def run(cmd):
    print("before")
    subprocess.call(cmd, shell=True)
    print("after")


def fetch(url):
    print("before")
    requests.get(url, verify=False)


def suppressed(cmd, url):
    subprocess.call(cmd, shell=True)  # nosemgrep: python.lang.security.audit.subprocess-shell-true.subprocess-shell-true
    hashlib.md5(cmd)  # NOSONAR
    requests.get(url, verify=False)  # nosemgrep NOSONAR
    requests.post(url, verify=False)  # NOSONAR nosemgrep
