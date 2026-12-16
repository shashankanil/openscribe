// Bindings for this Worker. Keep in sync with wrangler.jsonc and README.md.
declare namespace Cloudflare {
  interface GlobalProps {
    mainModule: typeof import("./index");
  }
  interface Env {
    DB: D1Database;
    AUTH_LIMIT: RateLimit;
    OAUTH_KV: KVNamespace;
    /** Screenshots and recordings (see src/attachments.ts). */
    MEDIA: R2Bucket;
    /** Phone Link relay Durable Object (src/link-relay.ts). */
    LINK_RELAY: DurableObjectNamespace<import("./link-relay").LinkRelay>;
    /** Per-user R2 quota in bytes, as a decimal string. */
    MEDIA_QUOTA_BYTES: string;
    /** Public origin, no trailing slash, e.g. https://openscribe-cloud.example.workers.dev */
    PUBLIC_URL: string;
    APP_DOWNLOAD_URL: string;
    /** Secrets (wrangler secret put …) */
    GOOGLE_CLIENT_ID: string;
    GOOGLE_CLIENT_SECRET: string;
    COOKIE_ENCRYPTION_KEY: string;
    /** Optional secret/var: restrict sign-in to one Google Workspace domain. */
    HOSTED_DOMAIN?: string;
  }
}
interface Env extends Cloudflare.Env {}
