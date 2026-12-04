# copy_roms.tcl — stage the memory-initialisation files for synthesis.
#
# $readmemh resolves relative to the process working directory, which for a
# project synthesis run is <project>.runs/synth_1, not the project directory.
# Copying the files there before synthesis is what makes the config shadow, the
# Identify images and the log blocks actually load; otherwise synthesis emits
# "could not open $readmem data file" and every ROM comes up as X.

set src [file normalize [file join [file dirname [info script]] .. rtl rom]]
set n 0
foreach f [glob -directory $src -types f *.mem] {
  file copy -force $f [pwd]
  incr n
}
puts "COPY_ROMS: staged $n files in [pwd]"
