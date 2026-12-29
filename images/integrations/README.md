# Documentation visuals

The SVG diagrams in this directory are editable source files. They use the
NeuralTrust product palette and describe integration behavior documented in this
repository. Update the diagram and its adjacent text together when that behavior
changes.

| Asset | Documentation source |
| --- | --- |
| `coding-agent-security-flow.svg` | `integrations/claude-code.mdx`, `integrations/cursor.mdx`, `integrations/codex.mdx`, `integrations/github-copilot.mdx` |
| `gateway-evaluation-flow.svg` | Gateway guides in `integrations/` and `trustguard/how-it-works.mdx` |

The product illustration at `../static/img/trustguard-product.svg` follows
`trustguard/api/evaluate.mdx` and `trustguard/concepts/policies.mdx`.

Each SVG includes a title and description. Pages embedding an image must also
provide descriptive `alt` text and explain any coverage limits in ordinary page
text so they remain readable on small screens.

For screenshots, record the product version, capture date, and example setup here.
Use a demo environment without customer information or credentials, and check
the image whenever the documented controls change.

## n8n screenshot

- File: `n8n-verdict-routing.png`
- Captured: 2026-12-29 from a local n8n 3.7.6 instance with
  `@neuraltrust/n8n-nodes-trustguard` 0.4.0.
- Workflow: [`trustguard-ask-approval.json`](../../examples/n8n/trustguard-ask-approval.json),
  adapted from the node's [four-verdict example](https://github.com/NeuralTrust/n8n-nodes-trustguard/blob/main/examples/workflows/01-input-gate-four-verdicts.json).
- The real n8n canvas shows the installed TrustGuard node and its four named
  outputs. A Switch after Report, Transform, and Block reads `trustguard.status`
  and routes Ask to a chat approval step. Ask leaves through Report or Transform
  from 0.4.0, and through Block from 0.2.0 to 0.3.0; it is not a fifth output.
- This is a configuration example. The capture shows the workflow before any
  run, and no live collector key, customer data, or external model connection
  was used.
- The chat participant is the approver in this demo. A production workflow that
  requires an authorized reviewer must use an authenticated approval channel
  restricted to those reviewers.
- To recapture, install the community node in a local demo instance, import the
  example workflow, and capture the canvas with all four outputs and the Ask
  approval branch visible.

## Logos

`logos/` holds the brand marks the home page and the integrations catalog show.
Marks drawn in `currentColor` are used as CSS masks so they follow the theme.
Added for the catalog on 2026-09-23:

- `haystack.svg`, `go.svg`: [Simple Icons](https://simpleicons.org) (CC0).
- `langfuse.svg`: [LobeHub icons](https://github.com/lobehub/lobe-icons) (MIT).
- `code.svg`, `globe.svg`: [Lucide](https://lucide.dev) (ISC).
- `kiro.svg`: [LobeHub icons](https://github.com/lobehub/lobe-icons) (MIT), added 2026-11-30.
- `portkey.png`: Portkey's docs favicon. `litellm.png`: LiteLLM's docs favicon.
