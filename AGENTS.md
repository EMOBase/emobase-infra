# Repository guidance

## `init.sh` modes

`init.sh` runs standalone and through `emobase`, which sets `EMOBASE_CLI=1`.

- Gate standalone-only hints, especially the closing `Next:` block, on
  `[[ "${EMOBASE_CLI:-}" != "1" ]]`. The CLI prints its own next step.
- Keep the generated `.env` summary lines in both modes; only the follow-up
  instructions are hidden.
- The same convention applies to `emobase-portal-deploy` and `emobase-deploy`.
  When you change it here, check both siblings in the same pass.

## Generated `.env`

The `.env` template is expanded by the shell. Do not put backticks in its
comments: they run as command substitution and print `command not found`.
Write the word plainly, for example `the keycloak database`.

## Verification

In a scratch copy of the checkout:

```bash
EMOBASE_CLI=1 ./init.sh --yes   # summary only
./init.sh --yes                 # summary plus Next
```

Do this in a temporary copy so a real `.env` is not overwritten.
