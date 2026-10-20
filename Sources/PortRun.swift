import Darwin
import Foundation

/// `CuotaIA --ports-run [--file <registro>] -- <comando…>` (alias `prun`): registra el comando exacto
/// y hace `execvp` en la misma terminal, sin cambiar de proceso ni de hábitos.
enum PortRun {
    static let usage = "uso: CuotaIA --ports-run [--file <registro.json>] -- <comando…>   (alias sugerido: alias prun='<ruta>/CuotaIA --ports-run --')"

    /// Lo que se registra para este comando: nombre del proyecto, carpeta, comando en forma normal y env filtrado.
    static func request(argv: [String], cwd: String, env: [String: String], environment: PortEnvironment) -> PinRequest? {
        guard !argv.isEmpty, !argv[0].isEmpty else {
            return nil
        }
        let name = PortModel.project(cwd: cwd, env: environment)?.name ?? (cwd as NSString).lastPathComponent
        return PinRequest(
            name: name,
            cwd: cwd,
            commandLine: PortCommandNormalizer.normalize(argv: argv),
            ports: [],
            env: PortEnvFilter.filter(env)
        )
    }

    static func resolves(_ command: String, path: String, isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> Bool {
        if command.contains("/") {
            return isExecutable(command)
        }
        return path.split(separator: ":").contains { isExecutable($0 + "/" + command) }
    }

    static func run(_ args: [String]) -> Int32 {
        guard let separator = args.firstIndex(of: "--") else {
            fputs(usage + "\n", stderr)
            return 2
        }
        let options = Array(args[..<separator])
        let argv = Array(args[(separator + 1)...])
        var url = PortRegistry.defaultURL
        if let index = options.firstIndex(of: "--file"), index + 1 < options.count {
            url = URL(fileURLWithPath: options[index + 1])
        }
        let cwd = FileManager.default.currentDirectoryPath
        guard let request = request(
            argv: argv, cwd: cwd, env: ProcessInfo.processInfo.environment, environment: PortEnvironment.live()
        ) else {
            fputs(usage + "\n", stderr)
            return 2
        }
        // Un comando que no existe no deja un registro huérfano.
        guard resolves(argv[0], path: ProcessInfo.processInfo.environment["PATH"] ?? "") else {
            fputs("ports-run: no se encontró \(argv[0]) en el PATH\n", stderr)
            return 127
        }
        PortRegistry(url: url).register(request, source: .wrapper)

        var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        execvp(argv[0], &cArgs)
        let error = String(cString: strerror(errno))
        fputs("ports-run: no se pudo ejecutar \(argv[0]): \(error)\n", stderr)
        return 127
    }
}
