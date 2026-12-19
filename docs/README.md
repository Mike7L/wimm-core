# Design docs

The reasons behind the rules in `AGENTS.md`: decisions, designs and the
measurements they rest on. They were written in the project's earlier private
repository and brought here on 2026-11-15, with personal details replaced.
Some mention code that is not in this repository (the legacy `Sources/Wimm`
Mac app, Reader, removed features); treat those parts as history.

| Area | Docs |
|---|---|
| Product and Studio | `Compass.md` (draft: the four product principles, a measure for each, where Wimm stood on 2026-12-10), `Wimm_Studio.md`, `Wimm_Studio_Design_Doc_2026-11-06.md`, `Studio_Vik.md`, `Studio_Angel_And_Demon.md`, `Studio_Eyes_Closed.md`, `Studio_Panels_Plan_2026-11-21.md`, `Vision_Document_iPhone_Mac_2026-11-02.md`, `Note_Naming_And_Secretary_Roles.md` |
| Notes and data safety | `One_Note_One_Media_Decision_2026-11-09.md`, `Note_Content_Resolver_Design_2026-11-10.md`, `Note_Place_And_Dates_Decision_2026-11-19.md`, `Derived_Audio_And_Silence_Map.md`, `Audio_Storage_And_Compression_Test_2026-11-09.md`, `Sync_Delete_Tombstones.md`, `Sync_Originals_Low_Priority_Plan_2026-11-26.md`, `Code_Hardening_Review_2026-11-14.md` |
| Knowledge base and search | `Knowledge_Base_Architecture_From_First_Principles.md`, `Search_Index_Decision.md`, `Document_Move_To_Library_Plan_2026-11-09.md`, `Secretary_Notes_In_Library_Plan_2026-11-10.md` |
| Privacy | `Private_Mode_Kill_Switch_Decision_2026-11-17.md`, `Local_Privacy_Gate_Experiment_2026-12-17.md` (experiment, no decisions: a local yes/no model as a send/withhold gate, first measurements, ideas); history: `Pseudonymization_Design.md`, `Secretary_Masked_Workspace.md` (removed) |
| Transcription and voices | `FluidAudio_Local_ASR_Diarization_Bakeoff.md`, `Phonon_2_5_Local_ASR_Test_2026-11-20.md`, `Parakeet_Warmup.md`, `Tera_TTS_Warmup_And_Memory.md`, `Transcription_Vocabulary_Biasing_Decision.md`, `Personal_Glossary.md`, `Speakers_Who_Is_Talking_Concept_2026-11-12.md` |
| Secretary | `Secretary_Dispatcher.md`, `Secretary_Packet_Mode.md`, `Secretary_File_Workflow.md`, `Secretary_On_iPhone.md` (passes on the phone through the Claude API), `Secretary_Diff_Apply.md` (removed mode), `Open_Items_Markers_Plan_2026-11-25.md` (open matters as `[D…]` markers: core, CLI and MCP built; display and buttons, step 8, not built), `Agent_Memory_Components_Article_2026-11-09.md` |
| Agents and MCP | `Task_Execution_Hosts_Review_2026-12-16.md` (review, no decisions: the three task paths Wimm has; proposal: Herdr `hc` + Tailscale as transport only, headless adapters and the file contract stay ours; stages; pilot run on Sofia-01 passed; stage 1 built; the Herdr link lives in `wimm-worker`), `Model_Tools_Inventory_2026-12-08.md` (inventory: which tools the agents and Алёна get, where the two sets differ; no decisions), `Tool_Eval.md` (`wimm-cli eval`: model-free checks of both read-tool sets on real cases), `Agent_Connection_MCP.md`, `iPhone_MCP_Relay_Design_2026-12-11.md` (proposal: remote MCP search on iPhone without Mac via Cloud Run + iOS NSE), `Agent_Inbox_Hook.md`, `Agent_Source_Import_Design_2026-11-21.md` (proposal: external material → source note), `Agent_Notes_Archive_2026-11-02.md` (history of the rules) |
| iOS | [iOS architecture review](iOS_Architecture_Review_2026-12-12.md), `iOS_New_UI_Plan_2026-11-21.md`, `iOS_Known_Issues.md`, `iOS_AirPods_Microphone_Check_2026-11-12.md`, `iOS_Battery_Measurement_Plan_2026-11-12.md` |
| Build, tests, cost | `Local_Build_Budget.md`, `Test_Runs.md`, `Architecture_Simplification_Plan.md`, `Architecture_Audit_Followup_2026-11-21.md` (what was taken from the audit, what was rejected, what changed), `Optional_Analysis_And_Cost_Tracking.md` |
