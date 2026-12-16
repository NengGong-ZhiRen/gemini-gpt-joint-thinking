// Offline-only CLI stand-in built into the test directory. No networking.
using System;
using System.Collections.Generic;
using System.Text;
using System.IO;
using System.Threading;
using System.Web.Script.Serialization;
class MockAgy {
    static string Get(string key) {return Environment.GetEnvironmentVariable(key) ?? "";}
    static int Main(string[] args) {
        var utf = new UTF8Encoding(false);
        Console.OutputEncoding = utf;
        var opt = new List<string>(args);
        if (opt.Contains("--version")) {Console.WriteLine("1.5.31"); return 0;}
        string mode=Get("TEST_AGY_MODE");
        if (opt.Contains("login")) {return mode=="signedout"?1:0;}
        if (opt.Contains("models")) {
            Console.WriteLine("other-model    Other\ngemini-test-high\tGemini Test\ngemini-test-low   Gemini Test Low");
            if(mode!="noxhigh") Console.WriteLine("gemini-4-neon-xhigh   Gemini Neon Extra High");
            return 0;
        }
        if(opt.Contains("--conversation") || opt.Contains("--continue") || opt.Contains("--dangerously-skip-permissions")) return 4;
        if(!opt.Contains("--sandbox") || !opt.Contains("--settings") || !opt.Contains("--disable-slash-commands") ||
            !opt.Contains("--input-format") || !opt.Contains("--output-format") || !opt.Contains("--model")) return 5;
        var codec=new JavaScriptSerializer(){ MaxJsonLength = 16777216 };
        var config=codec.Deserialize<Dictionary<string,object>>(args[opt.IndexOf("--settings")+1]);
        if(!config.ContainsKey("permissions") || (bool)config["allowNonWorkspaceAccess"]) return 6;
        string model=args[opt.IndexOf("--model")+1];
        string packet=new StreamReader(Console.OpenStandardInput(),utf).ReadToEnd();
        if(string.IsNullOrWhiteSpace(packet) || packet.TrimEnd().Contains("\n"))return 7;
        var data=codec.Deserialize<Dictionary<string,object>>(packet);
        string content=(string)((Dictionary<string,object>)data["message"])["content"];
        if(content.Contains("CODEX_PRIVATE_MARKER") && (content.Contains("Phase=review.") || content.Contains("Phase=r1.")))return 8;
        if(content.Contains("SECRET_MOCK_FILE_CONTENT") && string.Join(" ",args).Contains("SECRET_MOCK_FILE_CONTENT")) return 10;
        if(Get("TEST_AGY_RECORD")!="")File.WriteAllText(Get("TEST_AGY_RECORD"),content,utf);
        if(mode=="timeout") Thread.Sleep(6000);
        if(mode=="error") {Console.Error.WriteLine("SECRET_MOCK_FILE_CONTENT");return 12;}
        string id=Guid.NewGuid().ToString();
        Console.WriteLine(codec.Serialize(new { @event="init", conversation_id=id, init=new {model=mode=="wrong"?"other":model,permission_mode="request-review"}}));
        if(mode=="short")return 0;
        if(mode=="badjson")Console.WriteLine("not-json");
        if(mode=="tool")Console.WriteLine(codec.Serialize(new { @event="step_update", step_update=new {step_type="run_command"}}));
        string reply=mode=="blank"?" ":"Synthetic reviewer: C1, " + "\u672a\u9a8c\u8bc1";
        foreach(var imgPath in Directory.GetFiles(".","fig-*")){
            if(!content.Contains(Path.GetFileName(imgPath)))return 9;
            if(mode!="notrace")Console.WriteLine(codec.Serialize(new { @event="step_update", step_update=new {step_type="view_file", state="DONE", file=Path.GetFileName(imgPath)}}));
            if(mode!="noack") reply+=" [SEEN "+Path.GetFileName(imgPath)+"]";
        }
        var result=codec.Serialize(new { @event="result",result=new { status=mode=="failed"?"ERROR":"SUCCESS",conversation_id=mode=="mismatch"?Guid.NewGuid().ToString():id, response=reply,usage=new {output_tokens=5} } });
        Console.WriteLine(result);
        if(mode=="double") Console.WriteLine(result);
        return 0;
    }
}
