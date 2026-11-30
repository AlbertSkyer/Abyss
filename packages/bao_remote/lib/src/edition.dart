/// Product identity of the remote server and client, stamped at compile time
/// via `-DAPP_EDITION=Abyss` (defaults to `BaoCode`).
///
/// Compile-time constants ensure an Abyss AOT build drops BaoCode remote
/// paths, environment variables and binary names. Runtime helpers (`*For`)
/// default to the compiled edition so tests can also exercise both editions in
/// a single run without embedding BaoCode strings in Abyss builds.
abstract final class RemoteEdition {
  static const name = String.fromEnvironment(
    'APP_EDITION',
    defaultValue: 'BaoCode',
  );
  static const isAbyss = name == 'Abyss';

  static const serverRoot = isAbyss ? '.abyss-server' : '.baocode-server';
  static const serverBinary = isAbyss ? 'abyss-server' : 'baocode-server';
  static const serverWindowsBinary = isAbyss
      ? 'abyss-server.exe'
      : 'baocode-server.exe';
  static const serverBinaryNames = [serverBinary, serverWindowsBinary];
  static const serverDataVariable = isAbyss
      ? 'ABYSS_SERVER_DATA'
      : 'BAOCODE_SERVER_DATA';
  static const claudeDataPathVariable = isAbyss
      ? 'ABYSS_CLAUDE_DATA_PATH'
      : 'BAOCODE_CLAUDE_DATA_PATH';
  static const claudePathVariable = isAbyss
      ? 'ABYSS_CLAUDE_PATH'
      : 'BAOCODE_CLAUDE_PATH';
  static const sshAliasPrefix = isAbyss ? 'abyss' : 'baocode';
  static const tempPrefix = isAbyss ? 'abyss' : 'baocode';
  static const askpassDirVariable = isAbyss
      ? 'ABYSS_ASKPASS_DIR'
      : 'BAOCODE_ASKPASS_DIR';
  static const cliHookVariable = isAbyss
      ? 'ABYSS_IPC_HOOK_CLI'
      : 'BAOCODE_IPC_HOOK_CLI';
  static const cliExecutableVariable = isAbyss ? 'ABYSS_CLI' : 'BAOCODE_CLI';
  static const terminalProgram = isAbyss ? 'abyss' : 'baocode';

  static String serverRootFor(String edition) =>
      edition == 'Abyss' ? '.abyss-server' : serverRoot;

  static String serverBinaryFor(String edition) =>
      edition == 'Abyss' ? 'abyss-server' : serverBinary;

  static String serverWindowsBinaryFor(String edition) =>
      edition == 'Abyss' ? 'abyss-server.exe' : serverWindowsBinary;

  static List<String> serverBinaryNamesFor(String edition) => [
    serverBinaryFor(edition),
    serverWindowsBinaryFor(edition),
  ];

  static String serverDataVariableFor(String edition) =>
      edition == 'Abyss' ? 'ABYSS_SERVER_DATA' : serverDataVariable;

  static String claudeDataPathVariableFor(String edition) =>
      edition == 'Abyss' ? 'ABYSS_CLAUDE_DATA_PATH' : claudeDataPathVariable;

  static String claudePathVariableFor(String edition) =>
      edition == 'Abyss' ? 'ABYSS_CLAUDE_PATH' : claudePathVariable;

  static String sshAliasPrefixFor(String edition) =>
      edition == 'Abyss' ? 'abyss' : sshAliasPrefix;

  static String tempPrefixFor(String edition) =>
      edition == 'Abyss' ? 'abyss' : tempPrefix;

  static String askpassDirVariableFor(String edition) =>
      edition == 'Abyss' ? 'ABYSS_ASKPASS_DIR' : askpassDirVariable;

  static String cliHookVariableFor(String edition) =>
      edition == 'Abyss' ? 'ABYSS_IPC_HOOK_CLI' : cliHookVariable;

  static String cliExecutableVariableFor(String edition) =>
      edition == 'Abyss' ? 'ABYSS_CLI' : cliExecutableVariable;

  static String terminalProgramFor(String edition) =>
      edition == 'Abyss' ? 'abyss' : terminalProgram;
}
