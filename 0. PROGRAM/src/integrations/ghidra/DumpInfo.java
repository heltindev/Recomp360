// Dump the function list of the current Ghidra program to CSV + summary on stdout.
// Usage: analyzeHeadless ... -process SCUS_971.77 -noanalysis -scriptPath <dir> -postScript DumpInfo.java <out.csv>
import ghidra.app.script.GhidraScript;
import ghidra.program.model.listing.*;
import ghidra.program.model.address.*;
import java.io.*;
import java.util.*;

public class DumpInfo extends GhidraScript {
    @Override
    public void run() throws Exception {
        String[] args = getScriptArgs();
        String out = args.length > 0 ? args[0] : "functions.csv";
        FunctionManager fm = currentProgram.getFunctionManager();
        List<Function> funcs = new ArrayList<>();
        for (Function f : fm.getFunctions(true)) {
            if (!f.isExternal()) funcs.add(f);
        }
        funcs.sort((a, b) -> Long.compare(b.getBody().getNumAddresses(), a.getBody().getNumAddresses()));

        try (PrintWriter pw = new PrintWriter(new OutputStreamWriter(new FileOutputStream(out), "UTF-8"))) {
            pw.println("entry,size,name,thunk");
            long total = 0;
            int thunks = 0;
            for (Function f : funcs) {
                long sz = f.getBody().getNumAddresses();
                total += sz;
                if (f.isThunk()) thunks++;
                pw.printf("0x%08x,%d,%s,%s%n", f.getEntryPoint().getOffset(), sz,
                        f.getName().replace(",", ";"), f.isThunk());
            }
            println("DumpInfo: functions=" + funcs.size() + " thunks=" + thunks + " totalBytes=" + total + " csv=" + out);
            println("DumpInfo: top-25 largest functions:");
            for (int i = 0; i < Math.min(25, funcs.size()); i++) {
                Function f = funcs.get(i);
                println(String.format("  0x%08x  %6d  %s", f.getEntryPoint().getOffset(), f.getBody().getNumAddresses(), f.getName()));
            }
            println("DumpInfo: functions with 'main'/'entry'/'start' in the name:");
            int c = 0;
            for (Function f : funcs) {
                String n = f.getName().toLowerCase();
                if (n.contains("main") || n.equals("entry") || n.contains("start") || n.contains("libc")) {
                    println(String.format("  0x%08x  %6d  %s", f.getEntryPoint().getOffset(), f.getBody().getNumAddresses(), f.getName()));
                    if (++c >= 30) break;
                }
            }
        }
    }
}
