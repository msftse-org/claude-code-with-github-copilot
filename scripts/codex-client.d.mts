export interface CodexProfile {
  gateway: string;
  models: string[];
  defaultModel: string;
  githubLogin: string;
  copilotCredentialName: string;
  liteLLMUserId: string;
  keychainId: string;
  codexPath: string;
  nodePath: string;
  chatGptSignIn?: boolean;
  [key: string]: unknown;
}
export interface ConfigEdit {
  keyPath: string;
  value: unknown;
  mergeStrategy: string;
}
export interface ModelCatalog {
  models: Array<{ slug: string; context_window: number; max_context_window?: number; [key: string]: unknown }>;
}
export interface ModelRoutes {
  data: Array<{ model_name: string; litellm_params: Record<string, unknown>; model_info: Record<string, unknown> }>;
}
export function createCatalog(models: string[], routes: ModelRoutes, builtin: ModelCatalog): ModelCatalog;
export function configurationEdits(profile: CodexProfile, catalogPath: string, helperPath: string): ConfigEdit[];
export function bundledModels(codexPath: string, nodePath: string): Promise<ModelCatalog>;
export function withCodexConfig<T>(codexPath: string, home: string, operation: (call: (method: string, params: unknown) => Promise<Record<string, any>>) => Promise<T>): Promise<T>;
export function installCodex(profile: CodexProfile, routes: ModelRoutes, profilePath: string, home?: string): Promise<{ catalogPath: string; backup?: string }>;
export function readMcpResponse(response: Response, id?: string | number): Promise<Record<string, any> | undefined>;
export function forwardMcpRequest(request: Record<string, unknown>, options: {
  gateway: string; headers: Record<string, string>; sessionId?: string; protocolVersion?: string; fetcher?: typeof fetch;
  signal?: AbortSignal; timeoutMs?: number;
}): Promise<{ message: Record<string, any> | undefined; sessionId?: string }>;
export function runMcp(profilePath: string, options?: {
  expectedGateway?: string;
  expectedUserId?: string;
  input?: NodeJS.ReadableStream;
  output?: NodeJS.WritableStream;
  errorOutput?: NodeJS.WritableStream;
  fetcher?: typeof fetch;
  credentialProvider?: (profile: CodexProfile, helper: string) => Promise<Record<string, string>>;
}): Promise<void>;
