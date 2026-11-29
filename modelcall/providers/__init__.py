from .base import Completion, Provider, ProviderError, ToolCall, Turn


def create_provider(provider: str, model: str, params: dict, timeout: float) -> Provider:
    if provider in ("anthropic", "bedrock", "vertex", "foundry"):
        from .anthropic import AnthropicProvider

        return AnthropicProvider(model, params, timeout, platform=provider)
    if provider == "openai":
        from .openai_compat import OpenAICompatProvider

        return OpenAICompatProvider(model, params, timeout)
    if provider == "fake":
        from .fake import FakeProvider

        return FakeProvider(model, params, timeout)
    raise ProviderError("config_error", f"unknown provider {provider!r}")


__all__ = ["Completion", "Provider", "ProviderError", "ToolCall", "Turn", "create_provider"]
