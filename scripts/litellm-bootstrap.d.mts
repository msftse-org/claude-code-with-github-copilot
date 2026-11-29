export const CREDENTIAL_NAME: 'github-copilot-user';
export const DEFAULT_MODELS: readonly string[];

export interface CopilotModel {
  readonly api: 'chat' | 'responses';
  readonly maxInputTokens: number;
  readonly maxOutputTokens: number;
}

export const COPILOT_MODELS: Readonly<Record<string, CopilotModel>>;
export const COPILOT_RESPONSES_ROUTING: boolean;

export interface CopilotRoute {
  model_name: string;
  litellm_params: {
    model: string;
    custom_llm_provider?: 'github_copilot';
    litellm_credential_name: 'github-copilot-user';
  };
  model_info?: {
    mode?: 'responses';
    max_input_tokens: number;
    max_output_tokens: number;
  };
}

export function litellmOrigin(value: string): string;
export function isClaudeModel(model: unknown): boolean;
export function isApprovedCopilotModel(model: unknown): boolean;
export function validateModels(models: readonly string[], options?: { allowResponsesModels?: boolean }): string[];
export function copilotRoute(model: string): CopilotRoute;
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
  fetcher?: typeof fetch;
  sleep?: (milliseconds: number) => Promise<void>;
  attempts?: number;
  delayMs?: number;
  storePromptsInSpendLogs?: boolean;
  allowResponsesModels?: boolean;
}

export interface BootstrapResult {
  createdCredential: boolean;
  createdModels: string[];
  models: string[];
}

export function bootstrapLiteLLM(options: BootstrapOptions): Promise<BootstrapResult>;
