import type { NextConfig } from 'next';

// NEXT_PUBLIC_SAMPLE=true (scripts/build-try.mjs) builds the static sample for GitHub Pages:
// the console on recorded responses, no API routes, no Snowflake connection.
const sample = process.env.NEXT_PUBLIC_SAMPLE === 'true';

const nextConfig: NextConfig = {
  reactStrictMode: true,
  ...(sample
    ? {
        output: 'export',
        basePath: process.env.NEXT_PUBLIC_BASE_PATH ?? '',
        trailingSlash: true,
        // tsx only: the route.ts handlers, and with them every Snowflake call, are left out.
        pageExtensions: ['tsx'],
        distDir: '.next-try',
        images: { unoptimized: true },
      }
    : {
        // snowflake-sdk is a native/CJS package: it must stay external to the server
        // bundle or Next tries to trace and bundle its optional native dependencies.
        serverExternalPackages: ['snowflake-sdk'],
      }),
};

export default nextConfig;
