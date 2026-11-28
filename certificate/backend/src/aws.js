// Shared settings for the AWS SDK clients (SNS, Secrets Manager).
// On Floci, FLOCI_ENDPOINT points the SDK at the emulator (http://host.docker.internal:4566);
// on real AWS it is not set and the SDK uses the function's role automatically.

export function awsClientOptions() {
  const endpoint = process.env.FLOCI_ENDPOINT || process.env.SNS_ENDPOINT;
  return {
    region: process.env.AWS_REGION || 'us-east-1',
    ...(endpoint && {
      endpoint,
      credentials: {
        accessKeyId: process.env.AWS_ACCESS_KEY_ID || 'test',
        secretAccessKey: process.env.AWS_SECRET_ACCESS_KEY || 'test',
        sessionToken: process.env.AWS_SESSION_TOKEN,
      },
    }),
  };
}
