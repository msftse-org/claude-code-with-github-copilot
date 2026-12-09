export interface AccessOptions {
  client?: 'claude-code' | 'codex';
  githubLogin: string;
  litellmUrl: string;
  masterKey: string;
  fetcher?: typeof fetch;
}

export interface EnrolledAccess {
  action: 'enroll';
  client: 'claude-code' | 'codex';
  githubLogin: string;
  userId: string;
  key: string;
  expiresAt: string;
  models: string[];
  reusedUser: boolean;
  gateway: string;
}

export interface RevokedAccess {
  action: 'revoke';
  githubLogin: string;
  deleted: number;
}

export interface RevokedClientAccess {
  action: 'revoke-client';
  client: 'claude-code' | 'codex';
  githubLogin: string;
  deletedKeys: number;
}

export function manageEmployeeAccess(options: AccessOptions & { action: 'enroll' }): Promise<EnrolledAccess>;
export function manageEmployeeAccess(options: AccessOptions & { action: 'revoke' }): Promise<RevokedAccess>;
export function manageEmployeeAccess(options: AccessOptions & { action: 'revoke-client' }): Promise<RevokedClientAccess>;
