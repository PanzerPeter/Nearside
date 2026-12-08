import type { CapacitorConfig } from '@capacitor/cli';

const config: CapacitorConfig = {
  appId: 'app.nearside',
  appName: 'Nearside',
  webDir: 'dist',
  plugins: {
    // Capacitor 9 changed the default to 'native'. index.css folds
    // env(safe-area-inset-*) and the injected --safe-area-inset-* into
    // --safe-top/--safe-bottom, which only holds on the 'css' path; under
    // 'native' the WebView is padded on every phone and the app insets twice.
    SystemBars: {
      insetsHandling: 'css',
    },
    // The local mirror holds every message this device decrypted, so its file
    // is SQLCipher-encrypted; without these flags the plugin refuses to store a
    // passphrase at all (`lib/localdb.ts` `ensureSecret`).
    CapacitorSQLite: {
      androidIsEncryption: true,
      iosIsEncryption: true,
      iosKeychainPrefix: 'nearside',
    },
  },
};

export default config;
