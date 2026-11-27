/// Marker trait for the AI service. Commands are still dispatched through
/// `AppTrait::on_ffi_command`; this trait exists so other SDK modules can
/// downcast/obtain the AI app through BizHub without depending on app-ai.
pub trait BizAi: Send + Sync {}

#[derive(Debug, Default, Clone, Copy)]
pub struct DefaultAi;

impl BizAi for DefaultAi {}
