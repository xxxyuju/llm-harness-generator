package com.example.fuzzweb.controller;

import com.example.fuzzweb.dto.RunRequest;
import com.example.fuzzweb.service.RunService;
import org.springframework.stereotype.Controller;
import org.springframework.ui.Model;
import org.springframework.web.bind.annotation.*;

@Controller
public class FuzzController {

    private final RunService service;

    public FuzzController(RunService service){
        this.service=service;
    }

    @GetMapping("/")
    public String index(Model model){

        RunRequest req=new RunRequest();
        req.setLibraryName("libxml2");
        req.setVersion("latest");

        model.addAttribute("req",req);

        return "index";
    }

    @PostMapping("/run")
    public String run(@ModelAttribute RunRequest req,Model model){

        try{
            model.addAllAttributes(service.run(req));
        }catch(Exception e){
            model.addAttribute("log",e.getMessage());
        }

        return "result";
    }

}
