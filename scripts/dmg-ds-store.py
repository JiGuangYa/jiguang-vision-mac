#!/usr/bin/env python3
"""Reads and writes the Finder .DS_Store that lays out the installer disk image window.

    python3 -I scripts/dmg-ds-store.py dump <DS_Store>
    python3 -I scripts/dmg-ds-store.py write <finder DS_Store> <output> <layout.json> <App.app>

`write` keeps only what Finder alone can make, the background picture's alias and bookmark,
from a .DS_Store that Finder recorded (scripts/dmg-layout.sh), and writes everything else from
layout.json: window bounds without toolbar, sidebar, tab or status bars, icon size, text size,
and each item's position. So the window looks the same whichever Mac recorded it, whatever
that Mac's own Finder settings are.

Format: a buddy-allocated file holding a B-tree of records (file name, four-character code,
typed value), as described at https://metacpan.org/dist/Mac-Finder-DSStore/view/DSStoreFormat.pod.
Standard library only.
"""

import json
import plistlib
import struct
import sys

PAGE_SIZE = 0x1000


# ---- reading ---------------------------------------------------------------------------------

def _block(data, addresses, number):
    address = addresses[number]
    offset, size = address & ~0x1F, 1 << (address & 0x1F)
    return data[4 + offset:4 + offset + size]


def _read_record(buf, pos):
    (name_length,) = struct.unpack_from('>I', buf, pos)
    pos += 4
    name = buf[pos:pos + 2 * name_length].decode('utf-16-be')
    pos += 2 * name_length
    code, kind = buf[pos:pos + 4].decode('ascii'), buf[pos + 4:pos + 8].decode('ascii')
    pos += 8
    if kind == 'bool':
        value, pos = bool(buf[pos]), pos + 1
    elif kind in ('long', 'shor'):
        (value,), pos = struct.unpack_from('>I', buf, pos), pos + 4
    elif kind == 'type':
        value, pos = buf[pos:pos + 4].decode('ascii'), pos + 4
    elif kind in ('comp', 'dutc'):
        (value,), pos = struct.unpack_from('>Q', buf, pos), pos + 8
    elif kind == 'blob':
        (length,) = struct.unpack_from('>I', buf, pos)
        value, pos = bytes(buf[pos + 4:pos + 4 + length]), pos + 4 + length
    elif kind == 'ustr':
        (length,) = struct.unpack_from('>I', buf, pos)
        value, pos = buf[pos + 4:pos + 4 + 2 * length].decode('utf-16-be'), pos + 4 + 2 * length
    else:
        raise ValueError(f'unknown record type {kind!r}')
    return (name, code, kind, value), pos


def read(path):
    data = open(path, 'rb').read()
    magic, bud, info_offset, info_size, info_offset2 = struct.unpack_from('>I4sIII', data, 0)
    if magic != 1 or bud != b'Bud1' or info_offset != info_offset2:
        raise ValueError(f'{path} is not a .DS_Store file')
    info = data[4 + info_offset:4 + info_offset + info_size]
    (count,) = struct.unpack_from('>I', info, 0)
    addresses = struct.unpack_from(f'>{count}I', info, 8)
    pos = 8 + 4 * ((count + 255) // 256 * 256)
    (toc_count,) = struct.unpack_from('>I', info, pos)
    pos += 4
    toc = {}
    for _ in range(toc_count):
        length = info[pos]
        name = info[pos + 1:pos + 1 + length].decode('ascii')
        (toc[name],) = struct.unpack_from('>I', info, pos + 1 + length)
        pos += 1 + length + 4
    root, _levels, _records, _nodes, _page = struct.unpack_from('>5I', _block(data, addresses, toc['DSDB']), 0)

    records = []

    def walk(number):
        node = _block(data, addresses, number)
        rightmost, n = struct.unpack_from('>II', node, 0)
        pos = 8
        for _ in range(n):
            if rightmost:
                (child,) = struct.unpack_from('>I', node, pos)
                pos += 4
                walk(child)
            record, pos = _read_record(node, pos)
            records.append(record)
        if rightmost:
            walk(rightmost)

    walk(root)
    return records


# ---- writing ---------------------------------------------------------------------------------

def _encode_record(record):
    name, code, kind, value = record
    out = struct.pack('>I', len(name.encode('utf-16-be')) // 2) + name.encode('utf-16-be')
    out += code.encode('ascii') + kind.encode('ascii')
    if kind == 'bool':
        out += bytes([1 if value else 0])
    elif kind in ('long', 'shor'):
        out += struct.pack('>I', value)
    elif kind == 'type':
        out += value.encode('ascii')
    elif kind in ('comp', 'dutc'):
        out += struct.pack('>Q', value)
    elif kind == 'blob':
        out += struct.pack('>I', len(value)) + value
    elif kind == 'ustr':
        encoded = value.encode('utf-16-be')
        out += struct.pack('>I', len(encoded) // 2) + encoded
    else:
        raise ValueError(f'unknown record type {kind!r}')
    return out


def _sort_key(record):
    return (record[0].lower(), record[1])


def write(path, records):
    records = sorted(records, key=_sort_key)
    encoded = [_encode_record(r) for r in records]

    # Leaves hold as many records as fit in a page; with more than one leaf, a single internal
    # node holds the record between each pair of leaves. Our handful of records never needs
    # a third level.
    leaves, current, size = [], [], 8
    for index, item in enumerate(encoded):
        if current and size + len(item) > PAGE_SIZE:
            leaves.append(current)
            current, size = [], 8
        current.append(index)
        size += len(item)
    leaves.append(current)
    separators = []
    if len(leaves) > 1:
        # Promote the last record of every leaf but the final one into the internal node.
        for leaf in leaves[:-1]:
            separators.append(leaf.pop())
        if any(not leaf for leaf in leaves):
            raise ValueError('a record is too large for one page')

    # Block 0 is the allocator's own block, 1 is the DSDB header, then the nodes.
    node_blocks = []
    first_leaf = 2 if len(leaves) == 1 else 3
    for leaf in leaves:
        node_blocks.append(struct.pack('>II', 0, len(leaf)) + b''.join(encoded[i] for i in leaf))
    if separators:
        root_number = 2
        body = b''
        for leaf_number, separator in enumerate(separators):
            body += struct.pack('>I', first_leaf + leaf_number) + encoded[separator]
        internal = struct.pack('>II', first_leaf + len(leaves) - 1, len(separators)) + body
        node_blocks.insert(0, internal)
        levels = 1
    else:
        root_number = 2
        levels = 0
    dsdb = struct.pack('>5I', root_number, levels, len(records), len(node_blocks), PAGE_SIZE)
    payloads = [None, dsdb] + node_blocks

    def block_size(length):
        size = 32
        while size < length:
            size *= 2
        return size

    # The allocator block itself: block count, addresses, table of contents, 32 free lists.
    def info_block(addresses):
        out = struct.pack('>II', len(addresses), 0)
        padded = list(addresses) + [0] * ((len(addresses) + 255) // 256 * 256 - len(addresses))
        out += struct.pack(f'>{len(padded)}I', *padded)
        out += struct.pack('>I', 1) + bytes([4]) + b'DSDB' + struct.pack('>I', 1)
        out += free_lists
        return out

    # Lay blocks out in order, each aligned to its own size. Offsets 0–31 are the file header.
    sizes = [0] + [block_size(len(p)) for p in payloads[1:]]
    free_lists = b''
    # Room for 32 free-list counts and a few entries in each, filled in below.
    sizes[0] = block_size(len(info_block([0] * len(payloads))) + 32 * 4 + 96 * 4)

    offset = 32
    offsets = []
    for size in sizes:
        offset = (offset + size - 1) // size * size
        offsets.append(offset)
        offset += size
    addresses = [o | (s.bit_length() - 1) for o, s in zip(offsets, sizes)]

    # The allocator manages a 2 GiB space; everything the blocks don't use is free, split into
    # aligned power-of-two pieces, as Finder records it.
    free = {k: [] for k in range(32)}

    def release(start, end):
        while start < end:
            size = 1
            while start % (size * 2) == 0 and start + size * 2 <= end:
                size *= 2
            free[size.bit_length() - 1].append(start)
            start += size

    cursor = 0
    for start, size in sorted([(0, 32)] + list(zip(offsets, sizes))):
        release(cursor, start)
        cursor = start + size
    release(cursor, 1 << 31)
    free_lists = b''.join(struct.pack(f'>I{len(free[k])}I', len(free[k]), *sorted(free[k])) for k in range(32))

    info = info_block(addresses)
    if len(info) > sizes[0]:
        raise ValueError('allocator block overflow')
    payloads[0] = info

    image = bytearray(4 + offset)
    for (start, _size), payload in zip(zip(offsets, sizes), payloads):
        image[4 + start:4 + start + len(payload)] = payload
    struct.pack_into('>I4sIII', image, 0, 1, b'Bud1', offsets[0], len(info), offsets[0])
    image[20:24] = bytes.fromhex('0000100c')  # as Finder writes it; the rest of the header is zero
    open(path, 'wb').write(bytes(image))


# ---- the installer window --------------------------------------------------------------------

GUIDE_NAME = '安装说明.rtf'
# Hidden items, parked outside the window for people whose Finder shows hidden files.
HIDDEN_NAMES = ('.background', '.fseventsd', '.Trashes', '.DS_Store')


def layout_records(finder_records, layout, app_file):
    alias = None
    bookmarks = []
    for name, code, kind, value in finder_records:
        if name == '.' and code == 'icvp':
            alias = plistlib.loads(value).get('backgroundImageAlias')
        if name == '.' and code.startswith('pBB'):
            bookmarks.append((name, code, kind, value))
    if alias is None or not any(code == 'pBBk' for _, code, _, _ in bookmarks):
        raise SystemExit("Finder's .DS_Store has no background picture; was it set?")

    width, height = layout['window']
    x, y = 200, 120
    window = {
        'ContainerShowSidebar': False,
        'ShowSidebar': False,
        'ShowStatusBar': False,
        'ShowTabView': False,
        'ShowToolbar': False,
        'WindowBounds': f'{{{{{x}, {y}}}, {{{width}, {height}}}}}',
    }
    view = {
        'arrangeBy': 'none',
        'backgroundColorBlue': 1.0,
        'backgroundColorGreen': 1.0,
        'backgroundColorRed': 1.0,
        'backgroundImageAlias': alias,
        'backgroundType': 2,
        'gridOffsetX': 0.0,
        'gridOffsetY': 0.0,
        'gridSpacing': 100.0,
        'iconSize': float(layout['iconSize']),
        'labelOnBottom': True,
        'showIconPreview': True,
        'showItemInfo': False,
        'textSize': float(layout['textSize']),
        'viewOptionsVersion': 1,
    }
    records = [
        ('.', 'bwsp', 'blob', plistlib.dumps(window, fmt=plistlib.FMT_BINARY)),
        ('.', 'icvp', 'blob', plistlib.dumps(view, fmt=plistlib.FMT_BINARY)),
        ('.', 'vSrn', 'long', 1),
    ] + bookmarks
    positions = {
        app_file: layout['app'],
        'Applications': layout['applications'],
        GUIDE_NAME: layout['guide'],
    }
    hx, hy = layout['hidden']
    for index, name in enumerate(HIDDEN_NAMES):
        positions[name] = [hx + 120 * index, hy]
    for name, (ix, iy) in positions.items():
        records.append((name, 'Iloc', 'blob', struct.pack('>II', int(ix), int(iy)) + bytes.fromhex('ffffffffffff0000')))
    return records


def main(argv):
    if len(argv) == 3 and argv[1] == 'dump':
        for name, code, kind, value in read(argv[2]):
            if kind == 'blob' and value.startswith(b'bplist'):
                shown = plistlib.loads(value)
                for key in ('backgroundImageAlias',):
                    if key in shown:
                        shown[key] = f'<{len(shown[key])} bytes>'
            elif kind == 'blob' and code == 'Iloc':
                shown = struct.unpack('>II', value[:8])
            elif kind == 'blob':
                shown = f'<{len(value)} bytes>'
            else:
                shown = value
            print(f'{name!r:28} {code} {kind} {shown}')
        return 0
    if len(argv) == 6 and argv[1] == 'write':
        layout = json.load(open(argv[4], encoding='utf-8'))
        records = layout_records(read(argv[2]), layout, argv[5].rstrip('/').rsplit('/', 1)[-1])
        write(argv[3], records)
        if sorted(read(argv[3]), key=_sort_key) != sorted(records, key=_sort_key):
            raise SystemExit('the written .DS_Store does not read back the same')
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv))
