---
trigger: glob
globs: "Sources/*.swift"
---
# Video Finder iOS Build & Swift Rules
- Keep CODE_SIGNING_ALLOWED: NO in project.yml for unsigned SideStore IPA builds.
- When referencing types or helpers across separate files in Sources/, use internal visibility (remove private/fileprivate) and include required framework imports.
- Do not touch ShareExtension/Info.plist bundle ID prefix (com.frickenraygun.videofinder.ShareExtension).
