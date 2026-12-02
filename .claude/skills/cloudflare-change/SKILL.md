---
name: cloudflare-change
description: Procedure for an authorized Cloudflare Tunnel ingress, DNS, or Access change for the Toolbox host using the Cloudflare MCP server. Use whenever a task touches public routes, hostnames, cloudflared, or Access policies.
---

# Cloudflare change

Only make a change the user has explicitly authorized. Investigating is fine.

## Tools

- Use the `cloudflare` MCP server from the project `.mcp.json`
  (`https://mcp.cloudflare.com/mcp`, OAuth). If its tools are missing, the server
  may need approval or sign-in: ask the user to run `/mcp` in the Claude Code CLI
  (or `claude mcp list` to check status). Missing tools are a loading or
  authorization issue; do not switch to other credentials or API tokens.
- Search the MCP API schema before each request and request only the
  permissions needed. Never print tokens, tunnel credentials, environment
  values, or full LaunchAgent state.

## Tunnel ingress

Cloudflare manages this tunnel's ingress remotely. The remote configuration
overrides `config.yml` and contains additional routes.

1. Fetch the current remote tunnel configuration.
2. Save a private backup of it under the scratchpad directory (never commit it).
3. Apply only the reviewed change; preserve every unrelated route and setting.
   Never replace the remote configuration wholesale with the local file.
4. Verify the public response of the affected hostname (real content, not just
   a health route).
5. Update `config.yml` so the local reference stays consistent, in a PR.

## Access

- Preserve the shared “Philip secure” policy and all unrelated Access applications.
- `toolbox.contraption.co` uses first-party owner authentication; do not add
  bypass or service-token rules for testing.

## Known routes to keep

`fonts.contraption.co` → port 3002, `quesogpt.contraption.co` → 3001,
`philipandemma.com` and `www.philipandemma.com` → 3006. Existing domain
redirects are intentional. Check current DNS before assuming Bully Pulpit's
local deployment serves production.
