// OpenCode shell.env runs in the server. Install only on an explicitly chosen
// server/project; loading this file never changes the user's shell or config.
export const SessionLinks = async () => ({
  "shell.env": async (input, output) => {
    output.env.RC_OWNER_BACKEND = "opencode";
    output.env.RC_OPENER = `opencode:${input.sessionID}`;
    output.env.CLAUDE_CODE_SESSION_ID = "";
    output.env.RC_CLAUDE_ACCOUNT = "";
    const bin = process.env.RC_LINK_BIN;
    if (bin) output.env.PATH = `${bin}:${output.env.PATH || process.env.PATH || ""}`;
    if (process.env.RC_LINK_STATE) {
      output.env.RC_LINK_STATE = process.env.RC_LINK_STATE;
    }
  },
});
