#ifndef RUNNER_VIDEO_BENCH_H_
#define RUNNER_VIDEO_BENCH_H_

// omnidrop.exe --bench-video <file>: times this PC's video encoders on
// made-up pictures and writes the result to the file. For troubleshooting.
bool RunVideoBench(const wchar_t* command_line);

#endif  // RUNNER_VIDEO_BENCH_H_
