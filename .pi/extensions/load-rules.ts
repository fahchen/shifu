// Gives pi the rules in docs/agents, with the script that does it for Codex.
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

const script = fileURLToPath(new URL("../../.codex/hooks/load_rules.py", import.meta.url));

function load(ctx: ExtensionContext, event: "SessionStart" | "PostToolUse", command = ""): string {
  const input = JSON.stringify({
    hook_event_name: event,
    session_id: ctx.sessionManager.getSessionId(),
    tool_input: { command },
  });
  const output = execFileSync("python3", [script], { input, encoding: "utf8", timeout: 5000 });
  return output && JSON.parse(output).hookSpecificOutput.additionalContext;
}

export default function (pi: ExtensionAPI) {
  let atStart = "";
  const start = (_event: unknown, ctx: ExtensionContext) => {
    atStart = load(ctx, "SessionStart");
  };

  // After the last two, rules that were loaded before may not be in the context any more.
  pi.on("session_start", start);
  pi.on("session_compact", start);
  pi.on("session_tree", start);

  pi.on("before_agent_start", (event) => {
    event.systemPromptOptions.sections["project-rules"] = atStart;
  });

  pi.on("tool_result", (event, ctx) => {
    // The result of a nested call goes to the script that made it, not to the model.
    if (event.parentToolCallId) return;

    const { path, command, code } = event.input;
    const text = load(ctx, "PostToolUse", String(path ?? command ?? code ?? ""));
    if (text) {
      const { structuredContent } = event;
      return { content: [...event.content, { type: "text", text }], structuredContent };
    }
  });
}
