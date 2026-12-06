import type { NextConfig } from 'next';

const nextConfig: NextConfig = {
  // snowflake-sdk is a native/CJS package: it must stay external to the server
  // bundle or Next tries to trace and bundle its optional native dependencies.
  serverExternalPackages: ['snowflake-sdk'],
  reactStrictMode: true,
};

export default nextConfig;
