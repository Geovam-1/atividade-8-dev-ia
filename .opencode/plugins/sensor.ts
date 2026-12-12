export const SensorPlugin = async ({ directory, $ }) => {
  return {
    "tool.execute.before": async (input, output) => {
      // Só precisamos interceptar comandos do terminal.
      if (input.tool !== "bash") return;

      const command = String(output.args?.command ?? "");

      // Identifica tentativas de executar git commit.
      const isGitCommit =
        /\bgit\s+(?:(?:-[a-zA-Z]+|--[a-zA-Z-]+)(?:\s+\S+)?\s+)*commit\b/.test(command);

      if (!isGitCommit) return;

      console.log("[OPENCODE SENSOR] Validando commit...");

      const result = await $`bash ${directory}/sensor.sh`
        .cwd(directory)
        .quiet()
        .nothrow();

      const stdout = String(result.stdout ?? "");
      const stderr = String(result.stderr ?? "");

      if (result.exitCode !== 0) {
        throw new Error(
          [
            "COMMIT BLOQUEADO PELO SENSOR DE QUALIDADE.",
            "O código não atende aos critérios estabelecidos.",
            stdout,
            stderr,
            "Corrija os problemas apontados e tente novamente."
          ].join("\n")
        );
      }

      console.log("[OPENCODE SENSOR] Código aprovado.");
    }
  };
};
