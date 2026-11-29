#!/usr/bin/env python3
"""Parse and validate repos.txt, emitting the entries on stdout.

Usage: gen-matrix.py [--tsv] [repos.txt]

Default output is JSON:
{"repos": [{"owner": ..., "repo": ..., "github_repo": ...}, ...]}.
With --tsv it is one "owner<TAB>repo<TAB>github_repo" line per entry, which is
what mirror-all.sh loops over.

Each non-comment, non-blank line is: <sourcehut-owner> <sourcehut-repo>
[github-repo], whitespace-separated (any amount, so columns can be
space-aligned). github-repo defaults to sourcehut-repo when omitted.
Exits non-zero with a line-numbered ::error:: on a malformed config.
"""
import json
import re
import sys

GH_NAME_RE = re.compile(r'^[A-Za-z0-9._-]{1,100}$')


def main():
    args = sys.argv[1:]
    tsv = '--tsv' in args
    args = [a for a in args if a != '--tsv']
    path = args[0] if args else 'repos.txt'
    entries = []
    seen_src = {}
    seen_dst = {}
    errors = []

    with open(path, encoding='utf-8') as f:
        for lineno, raw in enumerate(f, start=1):
            line = raw.split('#', 1)[0].strip()
            if not line:
                continue
            fields = line.split()
            if len(fields) not in (2, 3):
                errors.append(f'{path}:{lineno}: expected 2 or 3 fields, got {len(fields)}: {raw.strip()!r}')
                continue

            owner, repo = fields[0], fields[1]
            gh_name = fields[2] if len(fields) == 3 else repo

            if not GH_NAME_RE.match(gh_name):
                errors.append(f'{path}:{lineno}: invalid github repo name {gh_name!r}')
                continue

            src_key = (owner, repo)
            if src_key in seen_src:
                errors.append(f'{path}:{lineno}: duplicate source ~{owner}/{repo} (first seen line {seen_src[src_key]})')
                continue
            if gh_name in seen_dst:
                errors.append(f'{path}:{lineno}: duplicate destination repo {gh_name!r} (first seen line {seen_dst[gh_name]})')
                continue

            seen_src[src_key] = lineno
            seen_dst[gh_name] = lineno
            entries.append({'owner': owner, 'repo': repo, 'github_repo': gh_name})

    if errors:
        for e in errors:
            print(f'::error::{e}', file=sys.stderr)
        sys.exit(1)

    if not entries:
        print(f'::error::no mirror entries found in {path}', file=sys.stderr)
        sys.exit(1)

    if tsv:
        for e in entries:
            print(f"{e['owner']}\t{e['repo']}\t{e['github_repo']}")
    else:
        print(json.dumps({'repos': entries}))
    print(f'parsed {len(entries)} mirror(s)', file=sys.stderr)


if __name__ == '__main__':
    main()
