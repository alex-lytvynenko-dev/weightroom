# Costs

weightroom's own monitoring is free: it runs locally and sends nothing. Cost comes only from Claude checks, and it depends on how you connect.

## Subscription (default)

With **Claude subscription** selected, each check runs through the `claude` command, using your Claude Pro or Max plan. There is no per-request charge. Checks count toward your plan's usage limits like any other use of Claude, so a small number of checks per day is negligible, but a very eager setting on a busy machine could use more of your allowance than you expect.

`ANTHROPIC_API_KEY` is deliberately removed from the environment of that command, so a key in your shell can never turn a subscription check into a billed one.

## API key

With **Anthropic API key** selected, each check is billed per token to your Anthropic account. weightroom shows a warning in Setup when you choose this, because cost is open-ended without a cap.

### Prices

Dollars per million tokens (MTok), as used by the estimate. Check the [Anthropic pricing page](https://platform.claude.com/docs/en/about-claude/pricing) for current values; prices are listed in `ClaudeModel` at the top of `Sources/WeightRoomCore/Settings.swift`.

| Model | Input | Output | Notes |
|---|---|---|---|
| Haiku 5.5 | $0.10 | $0.50 | Fastest and cheapest. Default for regular (automatic) checks. |
| Sonnet 5.5 | $2.00 | $10.00 | Balanced. Default for Check now and for hand-overs. |
| Opus 5.5 | $4.00 | $20.00 | More thorough reasoning. |
| Fable 5.2 | $8.00 | $40.00 | Most capable, premium price. |

### What one check costs

A typical check sends about 2,600 tokens (the machine facts, numbers, apps, models and the previous advice) and receives about 800 tokens (the analysis). At those sizes:

| Model | Per check |
|---|---|
| Haiku 5.5 | about $0.0007 |
| Sonnet 5.5 | about $0.013 |
| Opus 5.5 | about $0.026 |
| Fable 5.2 | about $0.053 |

After three API checks, weightroom replaces the assumption with the averages it measured from your own usage.

### How many checks to expect

The table in Setup shows, for every model, the cost per check and an estimate per day and per month based on your activity pattern, with your selected model highlighted. The examples below are illustrations at fixed rates, not predictions. The worst case is the daily limit times the per-check cost.

Examples at the default limits (at most 20 automatic checks a day, 30 days):

| Model | Illustration: 6 checks/day | Worst case: 20 checks/day |
|---|---|---|
| Haiku 5.5 | about $0.12 a month | about $0.40 a month |
| Sonnet 5.5 | about $2.38 a month | about $7.92 a month |
| Opus 5.5 | about $4.75 a month | about $15.84 a month |
| Fable 5.2 | about $9.50 a month | about $31.70 a month |

Manual checks come on top, priced at the Check now model (Sonnet 5.5 by default, about $0.013 each).

**Hand-overs.** When a regular Haiku check finds a case complicated, Sonnet 5.5 analyses it again, which adds about $0.013 to that check. Even if every check were handed over, 6 checks a day would cost about $2.50 a month. In practice most checks are routine and stay on Haiku. You can turn hand-overs off in Setup → Model.

## Protecting yourself

- **Monthly cap.** Setup → Sensitivity and limits → Monthly cap (default $5). When this month's spend reaches it, automatic checks stop and the dashboard says so. Manual checks ask for confirmation. Set 0 for no cap. The cap uses the usage ledger on this Mac, which records only checks made by weightroom; it is not your Anthropic invoice.
- **Daily limit** and **minimum gap** bound the number of automatic checks regardless of model.
- **Choose a cheaper model.** Haiku is enough for most checks. Pick a larger model only if its advice is clearly better for you.
- **Lower sensitivity.** *Calm* asks Claude only for larger changes.
- **Set an Anthropic spend limit** in the Console for the key you use, as a second safety net.

## What counts as a check

Only an actual Claude request is billed or counted. Sampling, status colours, the model-fit planner, rule-based advice and the live "since this check" strip are local and free.
