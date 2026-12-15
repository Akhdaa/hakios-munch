#!/usr/bin/env python3
"""tools/kit-efs-check.py EFS_IMAGE DIR: exit 1 when a file below DIR holds a 4 KiB block of the modem EFS image
(on a 4 KiB boundary of the file, where a copy of the image or an APFS block of it lies).

tools/make-kit.sh runs it on the phone's own EFS copies (fw-modem/efs-dump, fw-efs): they hold its IMEI and
must never reach a kit. Blank blocks (one byte repeated) are not compared.
"""
import hashlib
import os
import sys


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__.split('\n\n')[0])
    image, top = sys.argv[1:]
    data = open(image, 'rb').read()
    wanted = {hashlib.sha256(data[i:i + 4096]).digest() for i in range(0, len(data) - 4095, 4096)
              if data[i:i + 4096].count(data[i:i + 1]) != 4096}
    # a copy of the image, whole or inside another file, lies on 4 KiB boundaries (files, APFS blocks)
    for root, _, files in os.walk(top):
        for name in files:
            path = os.path.join(root, name)
            with open(path, 'rb') as f:
                while True:
                    block = f.read(4096)
                    if len(block) < 4096:
                        break
                    if hashlib.sha256(block).digest() in wanted:
                        print(f'kit-efs-check: {os.path.relpath(path, top)}', file=sys.stderr)
                        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
