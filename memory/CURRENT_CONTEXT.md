# Current Context

<!-- PROJECT-MEMORY-KIT:AUTOMATIC -->
- **Current focus:** Automatically choose free project ports and retry bind conflicts
- **Last completed step:** Added a deterministic free-port allocator, framework-aware command port rewriting, PORT environment assignment for Node projects, preflight avoidance of in-use ports, and up to five EADDRINUSE retries with launchd cleanup. Preserved pdfxxx's saved 5174 configuration.
- **What changed:** Added a deterministic free-port allocator, framework-aware command port rewriting, PORT environment assignment for Node projects, preflight avoidance of in-use ports, and up to five EADDRINUSE retries with launchd cleanup. Preserved pdfxxx's saved 5174 configuration.
- **What needs verification:** swift build -c release passed; standalone allocator/command harness passed occupied-range and Vite, Flutter, Django, FastAPI, Python HTTP command cases; app installed and codesign verified; game localhost, Wi-Fi and public URLs remained HTTP 200.
- **Next logical step:** Observe pdfxxx local start using its saved 5174 config; keep game unchanged.
- **Important warnings:** Automatic restart flow is compiled and its port-selection/command-rewrite logic is exercised in a harness; no full UI click-through of a future collision was performed.
- **Affected files:** Sources/LocalShareManager/ProjectModel.swift,Sources/LocalShareManager/ProjectPortCommand.swift,Local Share Manager settings for pdfxxx
- **Git status:** clean or unavailable
