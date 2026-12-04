# jcode secret

## Synopsis

```sh
jcode secret ?--new?
```

## Description

Prints the path of the file `web-secret` of the state folder. The file holds the shared secret of the web sign-in. The daemon makes the file when it starts with `--secret-login` ([Sign in with a shared secret](../../guides/passkey.md#sign-in-with-a-shared-secret)). The command never prints the secret.

## Options

| Option | Description |
|---|---|
| `--new` | Makes a new secret in the file, and ends each session of the web page. The daemon must run with `--secret-login`. |
