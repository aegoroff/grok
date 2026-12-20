const std = @import("std");

pub fn addTests(b: *std.Build, exe: *std.Build.Step.Compile, test_step: *std.Build.Step) void {
    const invalid_stdin = b.addRunArtifact(exe);
    invalid_stdin.addArgs(&.{ "stdin", "-p", "./patterns/", "-m", "YEAR", "-j" });
    invalid_stdin.setStdIn(.{ .bytes = "2026\n2027\n\xff\n2028\n" });
    invalid_stdin.expectExitCode(1);
    invalid_stdin.expectStdOutEqual(
        "{\"line\":1,\"matched\":true,\"pattern\":\"YEAR\",\"text\":\"2026\",\"properties\":{}}\n" ++
            "{\"line\":2,\"matched\":true,\"pattern\":\"YEAR\",\"text\":\"2027\",\"properties\":{}}\n",
    );
    invalid_stdin.expectStdErrMatch("Failed stdin match: error.InvalidUtf8");
    test_step.dependOn(&invalid_stdin.step);

    const fixtures = b.addWriteFiles();
    const invalid_patterns = [_]std.Build.LazyPath{
        fixtures.add("bad-definition.patterns", "foo BAD a\n"),
        fixtures.add("bad-property.patterns", "MONTH a\nBAD %{MONTH:1name}\n"),
    };
    for (invalid_patterns) |path| {
        const invalid_pattern = b.addRunArtifact(exe);
        invalid_pattern.addArgs(&.{ "string", "-p" });
        invalid_pattern.addFileArg(path);
        invalid_pattern.addArgs(&.{ "-m", "BAD", "-j", "a" });
        invalid_pattern.expectExitCode(1);
        invalid_pattern.expectStdOutEqual("");
        invalid_pattern.expectStdErrMatch("Failed to compile lib: error.InvalidPatternFile");
        test_step.dependOn(&invalid_pattern.step);
    }
}
