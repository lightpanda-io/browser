// Throws after the script has run, so the script completes and is code-cached.
setTimeout(() => { throw new Error('boom'); });
