# Security policy

## Reporting a vulnerability

Do not open a public issue for a security problem. Report it privately with **Report a
vulnerability** in the **Security** tab of this repository (GitHub private vulnerability
reporting): only the maintainer sees the report, and the fix can be prepared before the problem
is public.

A useful report says what an attacker can do, and how: the command or input, the config in use,
and the version (the `plugin` line of `stk doctor`). The temporary-environment recipe in
[CONTRIBUTING.md](CONTRIBUTING.md) keeps a reproduction free of your own data.

## Supported versions

Only the latest release gets fixes. The tracker runs with your own permissions: it reads your
Claude Code transcripts, writes to your data folder and to the canon, and reaches other hosts only
over your own ssh, when the config names a canon or nodes elsewhere.
