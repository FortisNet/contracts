# Secret scanning

Run `python3 tools/scan_secrets.py` from the repository root after staging
changes. The scanner checks the complete index, including new files. It
does not inspect ignored local configuration or rewrite history. It needs
Python 3 and Gitleaks 8.30.1 on PATH. CI checks every pushed snapshot and
pull request with the same scanner.

Run `python3 -B tools/test_secret_scan.py` to exercise the scanner in a
temporary repository. To check each local commit, use the same command
as CI in your Git pre-commit hook. Keep any existing hooks in place.

Credential fields in example files must be empty. A report gives a path,
line number and rule. Never paste a flagged value into an issue or log.
If a real credential has already been shared, revoke or rotate it with
its provider and check access logs.

The review file records SHA-256 digests of specific false positives.
A digest binds the rule, repository path and exact source lines. Inspect
each match before considering an exception. Never regenerate the list
from unreviewed results.

The reviewed entries are OpenZeppelin custom error names and public DER
test vectors in the vendored dependencies, and the names of the Algorand
contracts' stored fields, which the compiled files hold in base64, and the public
key of the account that deployed XFN on Hedera, which the ledger shows as
the token's admin key, and the address of XFN's asset contract on Stellar,
which the deployment record keeps in a field named token.
