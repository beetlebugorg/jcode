# Discussions

This page is for a person or an AI agent who starts a GitHub Discussion of roost to report a bug, give an idea, or ask a question.

A Discussion is a request. No work starts from it without the approval of the owner.

## Rules for each Discussion

- One subject for each Discussion.
- Write short sentences. State facts, and say what you did not check.
- Paste text as text. Remove each token, key, account id, and private path from a log before you paste it.
- Do not post a security problem here. Use [SECURITY.md](SECURITY.md).

## A bug

The coordinator of the project must see the fault. Give:

| Field | What to give |
|---|---|
| Version | The commit of roost, the version of ztcl (`ztcl --version`), and the platform. |
| Steps | The commands, with their options, from `serve` on. Say the isolation level and the model, or `fake:` with the steps of the fake provider. |
| Result | What roost gave: the state, the reason, and the transcript entries (`read ID --json`). |
| Expected | What you expect. |

## An idea

| Field | What to give |
|---|---|
| The use | What you want an agent or the coordinator to do, and why roost cannot do it today. |
| The surface | The command, the option, the tool, or the page that you propose, with one example. |
| What it must not break | The isolation levels, the sign-in, and the rule of no dependency. |

## A question

Say what you read first: the README or the design page. Then ask the question. The answer can become a change of that page.
