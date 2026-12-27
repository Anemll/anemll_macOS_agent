import { localHost } from './mac-ui.mjs';

// Keep manual pairing separate from Pi's prompt editor, model, session log,
// subprocess environment and history extensions.
function maskedToken(ctx) {
  if (!ctx.hasUI || !process.stdin.isTTY) throw new Error('Use /mac connect in interactive Pi.');
  return ctx.ui.custom((tui, _theme, _bindings, done) => {
    let value = '', invalid = false;
    function finish(result) {
      value = '';
      done(result);
    }
    return {
      invalidate() {},
      render(width) {
        return ['AnemllAgentHost token (hidden)   Enter to connect   Esc to cancel',
          invalid ? 'Copy a token from Client access in the Mac menu bar, then paste here.' : '  ' + '•'.repeat(value.length)]
          .map(line => line.slice(0, width));
      },
      handleInput(data) {
        if (['\x1b','\x03','\x04'].includes(data)) return finish(undefined);
        if (data === '\r' || data === '\n') {
          if (/^[a-f\d]{8}-(?:[a-f\d]{4}-){3}[a-f\d]{12}$/i.test(value)) return finish(value);
          invalid = true;
          value = '';
        } else {
          invalid = false;
          if (data === '\x7f' || data === '\b') value = value.slice(0,-1);
          else if (data === '\x15') value = '';
          else {
            const paste = data.replace(/^\x1b\[200~/,'').replace(/\x1b\[201~$/,'').trim();
            if (/^[0-9a-f-]+$/i.test(paste)) value = (value + paste).slice(0,37);
          }
        }
        tui.requestRender();
      }
    };
  });
}

export function desktopConnection({ prompt = maskedToken, client = localHost, initial = process.env.ANEMLL_TOKEN } = {}) {
  let credential = initial;
  let pending;
  async function connect(ctx, signal) {
    if (pending) return pending;
    pending = (async () => {
      const token = await prompt(ctx);
      if (!token) throw new Error('Connection cancelled. Use /mac connect when ready.');
      const health = await client(signal,token)('health');
      if (health.default_pointer !== 'agent' || health.system_input_allowed !== false)
        throw new Error('Disable system input and check the Mac host before connecting.');
      credential = token;
      return health;
    })();
    try { return await pending; } finally { pending = undefined; }
  }
  function request(ctx, signal = ctx.signal) {
    return async (path, body) => {
      if (!credential) {
        if (path === 'health') return connect(ctx, signal);
        throw new Error('Reconnect with /mac connect before continuing.');
      }
      const used = credential;
      try { return await client(signal,used)(path, body); }
      catch (error) {
        if (error.code !== 'desktop_unauthorized') throw error;
        if (credential === used) credential = undefined;
        // A rejected preflight is safe to retry. Never replay an action.
        if (path !== 'health') throw error;
        if (credential) return client(signal,credential)('health');
        return connect(ctx, signal);
      }
    };
  }
  return { connect, request };
}
