"""Data models for the Orion server."""
from typing import Annotated, List, Dict, Any, Optional
from pydantic import BaseModel, Field, StringConstraints, field_validator

Identifier = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=128)]
Timestamp = Annotated[float, Field(ge=0, lt=253402300799, allow_inf_nan=False)]


class Detection(BaseModel):
    """Object detection result."""
    label: Identifier
    confidence: float = Field(gt=0, le=1, allow_inf_nan=False)
    bbox: List[float]  # [x1, y1, x2, y2]
    track_id: Optional[int] = Field(default=None, ge=0, le=2**63 - 1)
    contextual_label: Optional[str] = None # e.g., "person (center)"
    
    @field_validator('bbox')
    @classmethod
    def validate_bbox(cls, v: List[float]) -> List[float]:
        """Require normalized top-left XYXY. Do not clamp pixel boxes into false evidence."""
        if len(v) != 4 or not (0 <= v[0] < v[2] <= 1 and 0 <= v[1] < v[3] <= 1):
            raise ValueError("Expected a positive-area normalized XYXY box")
        return v


class DetectionFrame(BaseModel):
    """Frame data with detections."""
    frame_id: Identifier
    timestamp: Timestamp
    image_data: Optional[str] = None  # Base64 encoded image
    detections: List[Detection] = []
    device_id: Optional[Identifier] = None # Added to match iOS FrameData
    vlm_description: Optional[str] = None # On-device VLM description

class PromptResponse(BaseModel):
    """Response to a user prompt."""
    type: str = "user_prompt_response"
    response_id: str
    question: str
    answer: str
    memory: Optional[Dict[str, Any]] = None
    timestamp: float
    error: Optional[str] = None

class WebSocketMessage(BaseModel):
    """Base model for all WebSocket messages."""
    type: str

class FrameDataMessage(WebSocketMessage):
    """WebSocket message containing frame data."""
    type: str = "frame_data"
    frame_id: Identifier
    timestamp: Timestamp
    image_data: Optional[str] = None
    detections: Optional[List[Detection]] = Field(default=None, max_length=128)
    device_id: Optional[Identifier] = None
    vlm_description: Optional[str] = None # On-device VLM description (optional, for split mode)

    @field_validator("detections")
    @classmethod
    def unique_tracks(cls, value):
        ids = [(d.label.casefold(), d.track_id) for d in value or [] if d.track_id is not None]
        if len(set(ids)) != len(ids):
            raise ValueError("Duplicate track in frame")
        return value


class UserPromptMessage(WebSocketMessage):
    """WebSocket message containing a user prompt/question."""
    type: str = "user_prompt"
    prompt_id: Identifier
    question: str = Field(min_length=1, max_length=4096)
    timestamp: Timestamp
    device_id: Optional[Identifier] = None

class AnalysisResult(BaseModel):
    """Enhanced analysis result."""
    scene_description: str
    contextual_insights: List[str] = []
    enhanced_detections: List[Dict[str, Any]] = []

class ServerResponse(BaseModel):
    """Server response message."""
    type: str = "live_update"
    frame_id: str
    analysis: AnalysisResult
    timestamp: float
    error: Optional[str] = None

class SystemStatus(BaseModel):
    """System status information."""
    total_frames: int = 0
    total_detections: int = 0
    average_confidence: float = 0.0
    active_connections: int = 0
    model_status: Dict[str, bool] = {}
    memory_usage: Dict[str, float] = {}
    
    @field_validator('average_confidence')
    @classmethod
    def validate_confidence(cls, v: float) -> float:
        """Validate confidence score."""
        if not 0.0 <= v <= 1.0:
            raise ValueError("average_confidence must be between 0 and 1")
        return v

class HealthCheck(BaseModel):
    """Health check response."""
    status: str  # "healthy", "degraded", or "unhealthy"
    timestamp: float
    services: Dict[str, bool]  # Service health status
    version: str
    error: Optional[str] = None
    
    @field_validator('status')
    @classmethod
    def validate_status(cls, v: str) -> str:
        """Validate health status."""
        valid_statuses = {"healthy", "degraded", "unhealthy"}
        if v not in valid_statuses:
            raise ValueError(f"status must be one of: {', '.join(valid_statuses)}")
        return v

class PacketEvent(BaseModel):
    """Represents a single event or 'packet' in the data flow."""
    event_type: str  # e.g., "ios_frame_received", "vlm_analysis_complete", "llm_reasoning_complete", "response_sent"
    timestamp: float
    source: str      # e.g., "iOS Device", "Server"
    destination: str # e.g., "Server", "Dashboard", "iOS Device"
    summary: str     # A brief description of the event
    payload: Dict[str, Any] # A summary of the data being passed, or full data if small

class ConfigurationMessage(WebSocketMessage):
    """WebSocket message containing configuration settings."""
    type: str = "configuration"
    processing_mode: str

class ForgetMemoryMessage(WebSocketMessage):
    """Explicit, scoped deletion for the local memory-only profile."""
    type: str = "forget_memory"
    device_id: Identifier
