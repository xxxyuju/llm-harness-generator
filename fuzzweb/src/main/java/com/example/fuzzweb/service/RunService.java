package com.example.fuzzweb.service;

import com.example.fuzzweb.dto.RunRequest;
import org.springframework.stereotype.Service;

import java.io.BufferedReader;
import java.io.File;
import java.io.InputStreamReader;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.*;

@Service
public class RunService {

    private static final String DEMO_DIR="/home/zhzhd/gradprj/demos/libxml2";
    private static final String SCRIPT=DEMO_DIR+"/run.sh";
    private static final String OUT=DEMO_DIR+"/out";

    public Map<String,Object> run(RunRequest req) throws Exception{

        ProcessBuilder pb=new ProcessBuilder("bash",SCRIPT);
        pb.directory(new File(DEMO_DIR));
        pb.redirectErrorStream(true);

        Process p=pb.start();

        BufferedReader r=new BufferedReader(new InputStreamReader(p.getInputStream()));
        StringBuilder log=new StringBuilder();
        String line;

        while((line=r.readLine())!=null){
            log.append(line).append("\n");
        }

        int code=p.waitFor();

        List<Map<String,String>> files=new ArrayList<>();

        Path out=Path.of(OUT);

        if(Files.exists(out)){
            Files.walk(out)
                    .filter(Files::isRegularFile)
                    .forEach(path->{
                        try{
                            Map<String,String> f=new HashMap<>();
                            f.put("name",path.getFileName().toString());
                            f.put("content",Files.readString(path));
                            files.add(f);
                        }catch(Exception ignored){}
                    });
        }

        Map<String,Object> result=new HashMap<>();
        result.put("libraryName",req.getLibraryName());
        result.put("version",req.getVersion());
        result.put("log",log.toString());
        result.put("exitCode",code);
        result.put("files",files);

        return result;
    }

}
