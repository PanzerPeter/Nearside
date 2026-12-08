import { describe, expect, it, vi } from 'vitest';

vi.mock('@capacitor/core', () => ({
  Capacitor: { getPlatform: () => 'web' },
  registerPlugin: () => ({
    enable: () => Promise.reject(new Error('not implemented on web')),
    disable: () => Promise.reject(new Error('not implemented on web')),
  }),
}));

describe('setScreenGuard', () => {
  it('resolves without calling the plugin off a device', async () => {
    const { setScreenGuard } = await import('./screen-guard');
    await expect(setScreenGuard(true)).resolves.toBeUndefined();
    await expect(setScreenGuard(false)).resolves.toBeUndefined();
  });
});

describe('screen security', () => {
  it('remembers the choice, and reads off when storage is missing', async () => {
    const { screenSecurityOn, setScreenSecurity } = await import('./screen-guard');
    expect(screenSecurityOn()).toBe(false);

    const store = new Map<string, string>();
    vi.stubGlobal('localStorage', {
      getItem: (k: string) => store.get(k) ?? null,
      setItem: (k: string, v: string) => void store.set(k, v),
      removeItem: (k: string) => void store.delete(k),
    });
    try {
      await setScreenSecurity(true);
      expect(screenSecurityOn()).toBe(true);
      await setScreenSecurity(false);
      expect(screenSecurityOn()).toBe(false);
    } finally {
      vi.unstubAllGlobals();
    }
  });
});
