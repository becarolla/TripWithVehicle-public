import { DEBUG, VERSION_CODE, VERSION_NAME } from 'BuildProfile';

// The private build is the only one that can send reports. Never commit a real endpoint or token.
// The private staging step injects them in an isolated build tree only.
export const PILOT_PERSONAL: boolean = DEBUG;
export const PILOT_BUILD: number = VERSION_CODE;
export const PILOT_VERSION: string = VERSION_NAME;
export const FEEDBACK_URL: string = '';
export const PILOT_ENDPOINT: string = '';
export const PILOT_TOKEN: string = '';
export const PILOT_UPLOAD_CONFIGURED: boolean = PILOT_PERSONAL &&
  /^https:\/\/[a-zA-Z0-9.-]+(?::[0-9]{1,5})?\/v1\/metrics$/.test(PILOT_ENDPOINT) &&
  /^[A-Za-z0-9_-]{32,256}$/.test(PILOT_TOKEN);
