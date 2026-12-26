"""Import optional vision and cloud dependencies only when the service is used."""
from importlib import import_module

_SERVICES = {
    "WebSocketManager": "websocket_manager",
    "LLMProcessor": "llm_processor",
    "ContextMemory": "context_memory",
    "ModelManager": "model_manager",
    "VisionProcessor": "vision_processor",
    "SupabaseService": "supabase_service",
}
__all__ = list(_SERVICES)


def __getattr__(name):
    if name not in _SERVICES:
        raise AttributeError(name)
    return getattr(import_module(f".{_SERVICES[name]}", __name__), name)
