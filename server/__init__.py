"""Orion server messages and optional, lazily loaded processing services."""
from . import services
from .models import AnalysisResult, DetectionFrame, HealthCheck, PacketEvent, ServerResponse, SystemStatus

__version__ = "1.0.0"
__author__ = "Riddhiman Rana"
VERSION_INFO = tuple(map(int, __version__.split(".")))

__all__ = [
    "__version__", "VERSION_INFO", "DetectionFrame", "ServerResponse",
    "AnalysisResult", "SystemStatus", "HealthCheck", "PacketEvent",
    "WebSocketManager", "LLMProcessor", "ContextMemory", "ModelManager",
    "setup_logger", "get_logger",
]


def __getattr__(name):
    if name in services.__all__:
        return getattr(services, name)
    if name in {"setup_logger", "get_logger"}:
        from . import utils
        return getattr(utils, name)
    raise AttributeError(name)
