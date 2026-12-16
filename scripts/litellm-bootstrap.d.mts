export const CREDENTIAL_NAME: 'github-copilot-user';
export const DEFAULT_MODELS: readonly string[];
export const DEFAULT_CODEX_MODEL: 'gpt-6.1-sol';
export const CONTENT_POLICY_FALLBACKS: Readonly<Record<string, readonly string[]>>;
export const SAFEGUARD_DECLINE_MODEL: 'claude-safeguard-decline';
export const SAFEGUARD_DECLINE_MESSAGE: string;
export function isCodexModel(model: unknown): model is string;
export function validateCodexModels(models: readonly string[]): string[];

export function litellmOrigin(value: string): string;
export function validateModels(models: readonly string[]): string[];
export function parsePromptStorage(value?: string): boolean | undefined;
export function configurePromptStorage(options: {
  litellmUrl: string;
  masterKey: string;
  enabled: boolean;
  fetcher?: typeof fetch;
  sleep?: (milliseconds: number) => Promise<void>;
  attempts?: number;
  delayMs?: number;
}): Promise<{ storeModelInDb: boolean; storePromptsInSpendLogs: boolean }>;

export interface BootstrapOptions {
  litellmUrl: string;
  masterKey: string;
  models?: readonly string[];
  codexModels?: readonly string[];
  fetcher?: typeof fetch;
  sleep?: (milliseconds: number) => Promise<void>;
  attempts?: number;
  delayMs?: number;
  storePromptsInSpendLogs?: boolean;
}

export interface BootstrapResult {
  createdCredential: boolean;
  createdModels: string[];
  models: string[];
  contentPolicyFallbacks: string[];
  createdSafeguardDeclineModel: boolean;
}

export function bootstrapLiteLLM(options: BootstrapOptions): Promise<BootstrapResult>;
