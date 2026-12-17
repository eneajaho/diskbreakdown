import Foundation

/// When a folder inside a project counts as regenerable.
///
/// A folder is listed only when its name matches, one of `markers` (all of them with `allMarkers`) sits in the SAME parent folder,
/// one of `inside` exists inside it (when the rule has any), and git does not track anything in it.
/// Rules are tried in order; the first that matches wins, so specific rules come before generic ones.
struct ProjectFolderRule: Sendable, Equatable {
    /// Exact folder name, a sub-path ("node_modules/.vite", ".angular/cache"), or a `*` glob ("cmake-build-*").
    let name: String
    let ecosystem: String
    /// At least one must exist in the parent. "*.csproj" = glob, "Assets/" = folder, "config/application.rb" = path.
    /// Empty = no marker needed (the signature alone identifies the folder).
    let markers: [String]
    /// At least one must exist inside the candidate. Empty = no content check.
    let inside: [String]
    let regenerate: String
    /// Level when git confirms the folder is ignored and holds no tracked file.
    let safety: Safety
    /// Level when the project is not in git, or git says the folder is neither ignored nor tracked. When git
    /// could not answer (not installed, failed, too slow) the level is always "Review first".
    let safetyWithoutGit: Safety
    var note: String?
    /// Every marker must exist, not just one (a Unity project has both "Assets/" and "ProjectSettings/").
    var allMarkers = false

    var firstComponent: String { String(name.split(separator: "/").first ?? Substring(name)) }
}

extension ProjectFolderRule {
    // Shorthand for the table below.
    private static func r(_ name: String, _ eco: String, _ markers: [String], _ inside: [String] = [], _ regenerate: String,
                          _ safety: Safety = .safe, _ noGit: Safety = .safe, note: String? = nil,
                          allMarkers: Bool = false) -> ProjectFolderRule {
        ProjectFolderRule(name: name, ecosystem: eco, markers: markers, inside: inside, regenerate: regenerate,
                          safety: safety, safetyWithoutGit: noGit, note: note, allMarkers: allMarkers)
    }

    static let rules: [ProjectFolderRule] = [
        // Node / JavaScript
        r("node_modules", "Node", ["package.json"], [".package-lock.json", ".modules.yaml", ".yarn-state.yml", ".yarn-integrity", ".bin"],
          "npm ci · pnpm install · yarn install · bun install", note: "pnpm and Bun share files with a global store, so less space may come back"),
        r("node_modules", "Deno", ["deno.json", "deno.jsonc"], [".deno"], "deno install"),
        r(".next", "Next.js", ["next.config.js", "next.config.mjs", "next.config.ts", "next.config.cjs", "package.json"],
          ["cache", "server", "build-manifest.json", "trace"], "next build"),
        r(".nuxt", "Nuxt", ["nuxt.config.ts", "nuxt.config.js", "nuxt.config.mjs"], [], "nuxi prepare"),
        r(".output", "Nuxt", ["nuxt.config.ts", "nuxt.config.js", "nitro.config.ts"], ["nitro.json"], "nuxt build", .review, .review,
          note: "May be a build waiting to be deployed"),
        r(".svelte-kit", "SvelteKit", ["svelte.config.js", "svelte.config.ts"], ["generated", "output"], "svelte-kit sync"),
        r(".turbo", "Turborepo", ["turbo.json"], ["cache"], "turbo run <task>"),
        r(".parcel-cache", "Parcel", ["package.json"], [], "parcel build"),
        r(".angular/cache", "Angular", ["angular.json"], [], "ng build"),
        r(".nx/cache", "Nx", ["nx.json"], [], "nx run <task>"),
        r(".nx/workspace-data", "Nx", ["nx.json"], [], "nx run <task>"),
        r(".docusaurus", "Docusaurus", ["docusaurus.config.js", "docusaurus.config.ts"], [], "docusaurus start"),
        r(".expo", "Expo", ["app.json", "app.config.js", "app.config.ts"], ["README.md", "devices.json", "settings.json"], "npx expo start"),
        r("coverage", "JS tests", ["package.json"], ["lcov.info", "coverage-final.json", "lcov-report", "index.html"],
          "npm test -- --coverage", .safe, .review),
        r(".nyc_output", "nyc", ["package.json"], [], "nyc"),
        r("dist", "JS / Python build", ["package.json", "vite.config.ts", "vite.config.js", "tsconfig.json", "pyproject.toml", "setup.py"], [],
          "npm run build · python -m build", .safe, .review, note: "Some libraries and GitHub Actions commit dist"),
        r("out", "Next.js / IntelliJ", ["next.config.js", "next.config.mjs", "next.config.ts", "*.iml"], [], "next build", .review, .review),
        r(".yarn/cache", "Yarn", [".yarnrc.yml"], ["*.zip"], "yarn install", .safe, .review, note: "Never when committed (zero-installs)"),
        r(".yarn/unplugged", "Yarn", [".yarnrc.yml"], [], "yarn install", .safe, .review),
        r(".cache", "Gatsby", ["gatsby-config.js", "gatsby-config.ts"], [], "gatsby build", .review, .review),
        // Python
        r(".venv", "Python", ["uv.lock", "poetry.lock", "Pipfile.lock", "pdm.lock", "requirements*.txt"], ["pyvenv.cfg"],
          "uv sync · poetry install · pip install -r requirements.txt"),
        r("venv", "Python", ["uv.lock", "poetry.lock", "Pipfile.lock", "pdm.lock", "requirements*.txt"], ["pyvenv.cfg"],
          "python -m venv venv && pip install -r requirements.txt"),
        r("env", "Python", ["uv.lock", "poetry.lock", "Pipfile.lock", "pdm.lock", "requirements*.txt"], ["pyvenv.cfg"],
          "python -m venv env && pip install -r requirements.txt", .safe, .review),
        r(".env", "Python", ["uv.lock", "poetry.lock", "Pipfile.lock", "pdm.lock", "requirements*.txt"], ["pyvenv.cfg"],
          "python -m venv .env", .review, .review, note: "Only a folder with pyvenv.cfg; a .env file is never touched"),
        r(".venv", "Python", ["pyproject.toml", "setup.py", "setup.cfg"], ["pyvenv.cfg"], "pip install -e .", .review, .review,
          note: "No lockfile: packages installed by hand would be lost"),
        r(".pixi/envs", "Pixi", ["pixi.toml", "pyproject.toml"], [], "pixi install"),
        r("__pycache__", "Python", ["*.py"], ["*.pyc"], "automatic"),
        r(".pytest_cache", "pytest", [], ["CACHEDIR.TAG"], "pytest"),
        r(".mypy_cache", "mypy", [], ["CACHEDIR.TAG"], "mypy"),
        r(".ruff_cache", "Ruff", [], ["CACHEDIR.TAG"], "ruff check"),
        r(".tox", "tox", ["tox.ini", "tox.toml", "pyproject.toml", "setup.cfg"], [], "tox"),
        r(".nox", "nox", ["noxfile.py"], [], "nox"),
        r("*.egg-info", "setuptools", ["setup.py", "setup.cfg", "pyproject.toml"], ["PKG-INFO"], "pip install -e .", .review, .review),
        r("htmlcov", "coverage.py", ["pyproject.toml", "setup.py", "setup.cfg", ".coveragerc"], ["index.html"], "coverage html", .safe, .review),
        // Swift / Xcode
        r(".build", "SwiftPM", ["Package.swift"], ["workspace-state.json", "checkouts", "artifacts", "debug", "release"], "swift build"),
        r("DerivedData", "Xcode", ["*.xcodeproj", "*.xcworkspace", "Package.swift", "project.yml"],
          ["Build", "Index.noindex", "ModuleCache.noindex", "Logs", "info.plist"], "build in Xcode"),
        r("Pods", "CocoaPods", ["Podfile"], ["Manifest.lock"], "pod install", .safe, .review),
        r("Carthage/Build", "Carthage", ["Cartfile", "Cartfile.resolved"], [], "carthage bootstrap", .safe, .review),
        r("Carthage/Checkouts", "Carthage", ["Cartfile.resolved"], [], "carthage checkout", .review, .review),
        r("build", "Xcode", ["*.xcodeproj", "project.yml"], ["Build", "Index.noindex", "Logs", "Products"], "xcodebuild", .safe, .review),
        r("build", "Xcode", ["*.xcodeproj", "project.yml"], ["DerivedData"], "the project's build or test script", .review, .review,
          note: "A script's build folder: DerivedData plus test logs and screenshots"),
        // Gradle / Android / Kotlin
        r("build", "Gradle", ["build.gradle", "build.gradle.kts"], ["tmp", "intermediates", "classes", "kotlin", "generated", "outputs", "reports"],
          "./gradlew assemble", .safe, .review),
        r(".gradle", "Gradle", ["settings.gradle", "settings.gradle.kts", "build.gradle", "build.gradle.kts", "gradlew"],
          ["buildOutputCleanup", "vcs-1", "file-system.probe"], "next Gradle build", note: "Run ./gradlew --stop first"),
        r(".kotlin", "Kotlin", ["build.gradle.kts", "settings.gradle.kts"], [], "next Gradle build"),
        r(".cxx", "Android NDK", ["build.gradle", "build.gradle.kts"], [], "next Gradle build"),
        r(".externalNativeBuild", "Android NDK", ["build.gradle", "build.gradle.kts"], [], "next Gradle build"),
        // Rust, Java
        r("target", "Rust", ["Cargo.toml"], ["CACHEDIR.TAG", ".rustc_info.json"], "cargo build"),
        r("target", "Maven", ["pom.xml"], ["classes", "maven-status", "maven-archiver", "surefire-reports", "test-classes"],
          "mvn package", .safe, .review),
        // Go, .NET
        r("vendor", "Go", ["go.mod"], ["modules.txt"], "go mod vendor", .review, .review, note: "Usually committed on purpose"),
        r("bin", ".NET", ["*.csproj", "*.fsproj", "*.vbproj"], ["Debug", "Release"], "dotnet build", .safe, .review),
        r("obj", ".NET", ["*.csproj", "*.fsproj", "*.vbproj"], ["project.assets.json", "*.nuget.g.props", "Debug", "Release"],
          "dotnet restore && dotnet build", .safe, .review),
        // Dart / Flutter
        r(".dart_tool", "Dart", ["pubspec.yaml"], ["package_config.json"], "dart pub get"),
        r("build", "Flutter", ["pubspec.yaml"], ["flutter_assets", "ios", "app", "web", "macos", "native_assets"], "flutter build", .safe, .review),
        // Ruby, PHP
        r("vendor/bundle", "Bundler", ["Gemfile"], ["ruby"], "bundle install", .safe, .review),
        r("tmp/cache", "Rails", ["config/application.rb"], [], "bin/rails tmp:clear"),
        r("vendor", "Composer", ["composer.json"], ["autoload.php"], "composer install", .safe, .review),
        // Elixir, Haskell
        r("_build", "Elixir", ["mix.exs"], ["dev", "test", "prod"], "mix compile"),
        r("deps", "Elixir", ["mix.exs"], [], "mix deps.get", .safe, .review),
        r(".elixir_ls", "ElixirLS", ["mix.exs"], [], "automatic"),
        r(".stack-work", "Haskell", ["stack.yaml"], [], "stack build"),
        r("dist-newstyle", "Haskell", ["cabal.project", "*.cabal"], ["cache"], "cabal build"),
        // Game engines
        r("Library", "Unity", ["Assets/", "ProjectSettings/"], ["ArtifactDB", "SourceAssetDB", "PackageCache"], "open in Unity (full reimport)",
          .review, .review, note: "Quit Unity first; reimporting a big project takes long", allMarkers: true),
        r("Temp", "Unity", ["Assets/", "ProjectSettings/"], [], "Unity", .review, .review, note: "Only while Unity is closed",
          allMarkers: true),
        r("Obj", "Unity", ["Assets/", "ProjectSettings/"], [], "Unity", .review, .review, allMarkers: true),
        r(".godot", "Godot", ["project.godot"], [], "open in Godot"),
        r("Intermediate", "Unreal", ["*.uproject"], [], "rebuild in Unreal", .review, .review),
        r("DerivedDataCache", "Unreal", ["*.uproject"], [], "Unreal", .review, .review),
        r("Binaries", "Unreal", ["*.uproject"], [], "rebuild in Unreal", .review, .review),
        // Infrastructure, Zig, CMake
        r(".terraform", "Terraform", ["*.tf"], ["providers", "modules"], "terraform init", .review, .review,
          note: "Holds backend settings; re-init may need credentials"),
        r("vendor", "Deno", ["deno.json", "deno.jsonc"], [], "deno install", .review, .review),
        r(".zig-cache", "Zig", ["build.zig"], [], "zig build"),
        r("zig-cache", "Zig", ["build.zig"], [], "zig build"),
        r("zig-out", "Zig", ["build.zig"], [], "zig build", .safe, .review),
        r("build", "CMake", ["CMakeLists.txt"], ["CMakeCache.txt"], "cmake -B build && cmake --build build"),
        r("cmake-build-*", "CLion", ["CMakeLists.txt"], ["CMakeCache.txt"], "reload the CMake project"),
        // Generic fallback for build/ next to a JS or Python project: only safe when git ignores it.
        r("build", "JS / Python build", ["package.json", "setup.py", "pyproject.toml"], [], "npm run build · python -m build", .safe, .review,
          note: "build/ sometimes holds checked-in scripts"),
    ]

    /// Never listed, whatever the markers say.
    static let neverRegenerable: Set<String> = [
        ".git", ".hg", ".svn", ".jj", ".swiftpm", ".bundle", ".idea", ".vscode", "xcuserdata", ".hypothesis",
        ".ipynb_checkpoints", "Saved", "terraform.tfstate.d", "fastlane", ".github", ".devcontainer", ".husky",
        "lib", "public", "assets", "packages", "src", "docs",
    ]

    /// Folders the search never descends into.
    static let doNotDescend: Set<String> = [".git", ".hg", ".svn", ".jj", "node_modules", ".Trash", "Pods", ".build"]
}

/// Shell-style matching for the simple patterns used in the rules (`*` and `?` only).
enum NamePattern {
    static func matches(_ name: String, _ pattern: String) -> Bool {
        guard pattern.contains("*") || pattern.contains("?") else { return name == pattern }
        return fnmatch(pattern, name, 0) == 0
    }
}
