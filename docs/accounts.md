# Accounts

What each provider allows, read on 31 December 2026. Look again before a release: these rules change.

| Account | How doomspeed uses it | Why this way |
|---|---|---|
| ChatGPT | "Continue with ChatGPT" in the app. Requests go from the phone to `api.openai.com` and count towards the plan. | OpenAI offers this to [open-source apps](https://developers.openai.com/siwc/token-sharing-open-source). A paid or remotely hosted app needs [OpenAI's approval](https://openai.com/form/sign-in-with-chatgpt-interest/) first. |
| Claude (Pro, Max, Team) | Signing in to Claude Code on a worker. | Anthropic [doesn't permit](https://code.claude.com/docs/en/legal-and-compliance) Claude logins inside other apps, or other apps using plan credentials. It does permit people to sign in to the unmodified Claude Code, also where a platform hosts it. |
| Google (AI Pro, Ultra) | Signing in to `agy` on a worker, which is used over the Agent Client Protocol. | [Google's terms](https://antigravity.google/terms) permit wrapping the unmodified program in another interface "via agent client protocol", and forbid using its credentials elsewhere. |
| ChatGPT for Codex | Signing in to Codex on a worker, with a device code. | Codex's own sign-in for machines without a browser. |
| Cursor, Nous Portal | Signing in to `cursor-agent` and Hermes on a worker. | Their own sign-in for machines without a browser. |
| OpenRouter | Signing in from the app gives it a key of its own. | [OAuth for apps](https://openrouter.ai/docs/guides/overview/auth/oauth). |
| Every other provider | A key from the provider, kept in the phone's Keychain. | |

What follows from this:

- Workers run the agents' programs as their makers publish them. doomspeed installs none and changes none.
- A sign-in on a worker passes through doomspeed like through a terminal: a link and a code to the phone, a code back. It
  is kept in memory while it lasts and never logged or written down.
- The app says "Sign in to Claude Code", not "Sign in with Claude", and doesn't use the providers' logos as its own. A
  mark stands next to the name of whom it belongs to, and nowhere else.
- Before doomspeed is sold, or runs agents for other people, OpenAI's and Anthropic's rules for commercial use apply.
