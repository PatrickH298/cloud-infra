"""Sends a Pushover notification, end-to-end encrypted.

Pushover's scheme (https://pushover.net/api#e2ee): the message and the title
are each encrypted on their own, and the request says encrypted=1.

  1. gzip the plaintext;
  2. a random 16-byte IV;
  3. AES-256-CBC with PKCS7 padding, the 256-bit key and the IV;
  4. HMAC-SHA256 over IV + ciphertext, with the same key;
  5. base64 of IV + ciphertext + HMAC.

The key is the 64-hex-character key entered in the Pushover apps. The
priority is not encrypted.

modules/alerts.nix wraps this as cloud-alert, with the VM's settings. By hand:

  sudo cloud-alert --title "Test" "Hello"
  journalctl -n 10 -o cat | sudo cloud-alert --title "Some lines" -
"""

import argparse
import base64
import gzip
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

from cryptography.hazmat.primitives import hashes, hmac, padding
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

# Pushover takes 1024 characters.
MAX_MESSAGE = 1000


def parse_key(hex_key):
    key = bytes.fromhex(hex_key.strip())
    if len(key) != 32:
        raise ValueError("the E2EE key must be 64 hex characters (256 bits)")
    return key


def encrypt(key, text):
    """Encrypts one field as Pushover's apps expect it."""
    data = gzip.compress(text.encode("utf-8"), compresslevel=9, mtime=0)
    iv = os.urandom(16)
    padder = padding.PKCS7(128).padder()
    padded = padder.update(data) + padder.finalize()
    encryptor = Cipher(algorithms.AES(key), modes.CBC(iv)).encryptor()
    ciphertext = encryptor.update(padded) + encryptor.finalize()
    mac = hmac.HMAC(key, hashes.SHA256())
    mac.update(iv + ciphertext)
    return base64.b64encode(iv + ciphertext + mac.finalize()).decode("ascii")


def send(settings, title, message, priority, attempts=3):
    """Sends one notification. Raises after the last failed attempt."""
    key = parse_key(settings["e2ee_key"])
    body = urllib.parse.urlencode({
        "token": settings["token"].strip(),
        "user": settings["user"].strip(),
        "encrypted": "1",
        "priority": str(priority),
        "title": encrypt(key, title),
        "message": encrypt(key, message),
    }).encode()
    last_error = None
    for attempt in range(attempts):
        if attempt:
            time.sleep(5 * attempt)
        try:
            with urllib.request.urlopen(os.environ["PUSHOVER_API_URL"], data=body, timeout=30) as response:
                reply = json.load(response)
            if reply.get("status") == 1:
                return
            last_error = f"Pushover refused the message: {reply.get('errors')}"
        except urllib.error.HTTPError as error:
            last_error = f"Pushover answered {error.code}: {error.read().decode('utf-8', 'replace')[:300]}"
            # A bad request or credentials: retrying will not help.
            if 400 <= error.code < 500:
                break
        except OSError as error:
            last_error = f"could not reach Pushover: {error}"
    raise RuntimeError(last_error)


def main():
    parser = argparse.ArgumentParser(description="Send an end-to-end encrypted Pushover notification.")
    parser.add_argument("message", help='the message, or "-" to read it from standard input')
    parser.add_argument("--title", required=True)
    parser.add_argument("--priority", type=int, default=0, choices=range(-2, 2))
    parser.add_argument("--config", required=True, help="JSON with a pushover object: token, user, e2ee_key")
    args = parser.parse_args()
    # Standard input, so that log lines never show in a process list.
    message = sys.stdin.read() if args.message == "-" else args.message
    try:
        with open(args.config, encoding="utf-8") as file:
            settings = json.load(file)["pushover"]
        send(settings, args.title, message.strip()[:MAX_MESSAGE] or "(no details)", args.priority)
    except (OSError, KeyError, ValueError, RuntimeError) as error:
        print(f"pushover-e2ee: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
