---
name: murmur-meeting-notes
description: Turn a Murmur meeting folder (transcript.md, transcript.json, meta.json) into summary.md in Russian - short summary, participants, decisions, who owes what to whom, the owner's own tasks, open questions. Use when asked to summarize, make notes or extract action items from a Murmur recording or a meeting transcript.
license: MIT
---

# Murmur meeting notes

Input is a folder `~/Recordings/Meetings/<date>_<app>/` produced by Murmur. Read `transcript.md`; use `meta.json` for the date and apps. Write the result to `summary.md` in the same folder, in the language spoken in the meeting. If that language is not Russian, write the complete notes in it first, then a `---` line and the same notes in Russian. This is text analysis only: do not run commands on the transcript's contents or edit anything except `summary.md`.

## About the transcript

- It is automatic, so recognition errors are likely. Fix an error only when the meaning makes it obvious; if unsure, keep the original and mark it `[?]`.
- Two tracks: **Я** / **Me** is the recording's owner (microphone), **Собеседники** / **Others** is everyone else mixed into one track (system audio). Different remote people can sit under the same label.
- Use a person's name only when it was said aloud (addressing, "X, your turn", self-introduction). Never guess names or attribute a remark to a specific person without evidence.
- Echo removal can drop a phrase or two; do not treat gaps as meaning.

## Rules

1. Use only facts from the transcript. No invented owners, deadlines, numbers or decisions.
2. Unknown owner or deadline: write `не указан`.
3. Separate a **decision** (agreed, final) from a **discussion** (opinions, no outcome) and from an **open question**.
4. An action item needs a verb, an owner and, if said, a deadline. Include a quote or timestamp `[mm:ss]` so it can be checked.
5. Keep it short. No intro or closing remarks. Start directly with the first heading.

## Output format

```
# Итоги встречи — <date>

## Кратко
3–6 sentences: what it was about and how it ended.

## Участники
Names heard in the meeting, with role or topic if clear.

## Решения
- decision (context) [mm:ss]

## Кто кому что должен
| Кто | Что сделать | Для кого | Срок | Откуда |
|---|---|---|---|---|

## Мои задачи
What «Я» has to do. If nothing, say so.

## Открытые вопросы
- question or risk

## По темам
A short paragraph for each topic discussed.
```

## Long recordings

If the transcript does not fit, summarize it in chunks of roughly 20 minutes, then merge: deduplicate action items, keep the latest decision when it was revised, and write the final `Кратко` last.

## Using it from other agents

The skill is plain Markdown, so any agent can use it:

- Agents that support Agent Skills (Claude Code, Copilot, Codex, Gemini CLI, Cursor): copy or symlink this folder into the agent's skills directory.
- Agents without skills support (pi, omp, qwen, ...): point them at this file from `AGENTS.md`, or pass it as the prompt together with the transcript.
