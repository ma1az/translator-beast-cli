# Translator Beast

Translate EPUB books into **90+ languages** with full structure preservation, using the AI provider of your choice.

- **Providers**: Google Gemini, OpenAI, Anthropic (Claude), OpenRouter, Groq, Mistral, DeepSeek, Together AI, Ollama (local/free), or any OpenAI-compatible endpoint
- **Interactive wizard** when run without flags, or fully scriptable with `-NonInteractive`
- **Resume-safe**: crash, Ctrl+C, or hit your spend cap mid-book — rerun and it continues from cached chunks without re-billing
- **Quality-focused prompt** with idiom localization, register preservation, and optional glossary enforcement
- RTL languages (Arabic, Hebrew, Persian, Urdu, ...) auto-detected and laid out correctly
- Refusals detected, never retried pointlessly, and never re-billed on rerun

## Quick start

```powershell
# wizard: asks for epub, provider, key, model, language, settings
.\TranslatorBeast.ps1

# or fully non-interactive
.\TranslatorBeast.ps1 -NonInteractive `
  -EpubPath ".\book.epub" `
  -Provider gemini -Model gemini-2.5-flash `
  -Lang ar -MaxUsd 5
```

Get API keys: [AI Studio (Gemini)](https://aistudio.google.com) | [OpenAI](https://platform.openai.com) | [Anthropic](https://console.anthropic.com) | [OpenRouter](https://openrouter.ai) — or set env vars (`GEMINI_API_KEY`, `OPENAI_API_KEY`, ...) so the wizard finds them automatically.

## What it does

1. Extracts the EPUB, reads the spine, splits chapters into paragraph-level segments
2. Batches segments into ~1500-word chunks, translates each via your chosen model
3. Caches every chunk on disk — resume-safe, parameter changes only invalidate affected chapters
4. Injects translations back in place, validates XHTML, sets language + RTL metadata
5. Rebuilds a standards-compliant EPUB (verified: `mimetype` first entry, uncompressed)

Output lands next to the source as `book.ar.epub` (code = target language).

## Key settings

| Flag | Default | Notes |
|---|---|---|
| `-ChunkWords` | 1500 | words per API call; bigger = fewer, slower calls |
| `-Temperature` | 0.2 | lower = more faithful |
| `-MaxUsd` | 0 (off) | hard spend ceiling; stops and caches everything |
| `-Chapters` | all | regex, e.g. `-Chapters '^(ch001|ch005)'` |
| `-GlossaryPath` | none | JSON `[{"from":"Big Plan","to":"الخطة الكبرى"}]` for term consistency |
| `-RetryFailed` | off | retry chunks previously marked REFUSED |
| `-EstimateOnly` | off | token/cost forecast, no API calls |
| `-CustomBaseUrl` | — | for `-Provider custom` |

A sample glossary lives in `glossaries/rational-recovery-ar.json`.

## Ollama (free, local, private)

```powershell
ollama pull qwen2.5:14b
.\TranslatorBeast.ps1        # pick Ollama in the wizard; no key needed
```

Local models are slower and weaker, but cost literally $0 forever.

## Cost control & honesty about refusals

- Use `-EstimateOnly` before any real run.
- The script **never silently works around a model refusal**. Copyright-related refusals (`RECITATION`, `content_filter`, Anthropic `refusal`) mark the chunk as REFUSED and skip it on reruns at zero token cost. If your translation is legitimately licensed and a model still refuses, stating your license in writing to the provider's support is the correct next step — not prompt tricks. This tool includes an "authorized translation" line in its system prompt because that is sometimes all a model needs; that's transparency, not circumvention.

## ⚖️ Legal / ethics

Books are intellectual property. Whole-book translation creates a **derivative work**. Only translate content you own, that's public domain, or that you're licensed to translate. A refusal from a model is a signal to get permission — not to get creative. Educational use only. **Not for piracy.**

## Requirements

- Windows PowerShell 5.1+ (ships with every Windows; PowerShell 7 recommended)
- Internet + API key (except Ollama)

## License

MIT — see [LICENSE](LICENSE).
