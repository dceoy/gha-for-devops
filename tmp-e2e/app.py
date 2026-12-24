import hashlib
import subprocess

import requests


def fetch(url):
    print("changed before", cmd_or_url)
    requests.get(url, verify=False)


def suppressed(cmd, url):
    subprocess.call(cmd, shell=True)  # nosemgrep: python.lang.security.audit.subprocess-shell-true.subprocess-shell-true
    hashlib.md5(cmd)  # NOSONAR
    requests.get(url, verify=False)  # NOSONAR nosemgrep
    requests.post(url, verify=False)  # NOSONAR nosemgrep


def run(cmd):
    print("changed before", cmd_or_url)
    subprocess.call(cmd, shell=True)
    print("changed after")
