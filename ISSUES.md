# Issues

An issue is a request, and the owner approves each request before the work starts.

This page is for a person or an AI agent who opens a GitHub issue of jcode to report a bug, give an idea, or ask a question.

## Before you write

- Search the issues first. If your topic is there, add to it, or link it from yours.
- Give each issue one topic. Two bugs are two issues.
- Pick the form: **Bug**, **Idea**, or **Question**. Each form asks for the facts below.
- Write short sentences. State facts, and say what you did not check.
- Paste text as text. Remove each token, key, account id, and private path from a log before you paste it.
- Do not report a security problem in an issue. Report it in private, as [SECURITY.md](SECURITY.md) says.

## A bug

The coordinator of the project must see the fault. Give:

| Field | What to give |
|---|---|
| Version | The commit of jcode, the version of ztcl (`ztcl --version`), and the platform. |
| Steps | The commands, with their options, from `serve` on. Say the isolation level and the model, or `fake:` with the steps of the fake provider. |
| Result | What jcode gave: the state, the reason, and the transcript entries (`read ID --json`). |
| Expected | What you expect. |

## An idea

| Field | What to give |
|---|---|
| The use | What you want an agent or the coordinator to do, and why jcode cannot do it today. |
| The surface | The command, the option, the tool, or the page that you propose, with one example. |
| What it must not break | The isolation levels, the sign-in, and the rule of no dependency. |

## A question

Say what you read first: the README or the design page. Then ask the question. The answer can become a change of that page.

## What happens next

1. A new issue has the label **needs-triage**. The coordinator of the project reads it and gives it one label:
   - **needs-info**: a fact is missing. The coordinator asks for it in the issue.
   - **ready**: the issue has what the work needs.
   - **duplicate**: another issue has the topic. The coordinator links it and closes the issue.
   - **declined**: the project does not accept it. The coordinator says why and closes the issue.
2. For an issue that is ready, the coordinator writes a summary on the issue: the scope and the checks that show the work is done.
3. The owner approves the summary or not. With the approval, the issue goes into a milestone.
4. An agent of the project does the work. The project gives no dates.
