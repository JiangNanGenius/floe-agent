// SPDX-License-Identifier: MPL-2.0
using System.IO.Compression;
using Floe.Windows;

internal static class OfficeDelivery
{
    private static void Check(bool valid, string name)
    {
        if (!valid) throw new InvalidDataException(name);
        Console.WriteLine("PASS " + name);
    }

    internal static void Verify()
    {
        var issued = (Volume: 4u, Index: 19UL);
        var file = new WorkspaceTransfer.OpenVersion("Report - Copy.docx",issued,100,200,300,null);
        Check(OfficeCopyDelivery.Matches(issued,file.Path,file),"issued copy");
        Check(!OfficeCopyDelivery.Matches(issued,file.Path,file with { Id=(4,20) }),"same stamp different file");
        Check(!OfficeCopyDelivery.Matches(issued,file.Path,file with { Id=(5,19) }),"other volume");
        Check(!OfficeCopyDelivery.Matches(issued,"Other.docx",file),"different destination");
        Check(!OfficeCopyDelivery.Matches(default,file.Path,file with { Id=default }),"missing identity");
        var edits = new Dictionary<int,string> { [0]="我的修改" };
        var pending = new Dictionary<int,string>(edits);
        Check(OfficeCopyDelivery.SameEdits(3,3,"甲","甲",edits,pending),"same click and edits");
        Check(!OfficeCopyDelivery.SameEdits(3,5,"甲","甲",edits,pending),"switch away and back");
        Check(!OfficeCopyDelivery.SameEdits(3,3,"甲","乙",edits,pending),"editor changed");
        pending[0]="保留";
        Check(!OfficeCopyDelivery.SameEdits(3,3,"甲","甲",edits,pending) && pending[0]=="保留","other field kept");

        var temp = Directory.CreateTempSubdirectory("floe-office-");
        try { Publish(temp.FullName,edits); }
        finally { temp.Delete(true); }
    }

    private static void Publish(string root, Dictionary<int,string> edits)
    {
        const string name="Report.docx", destination="Report - Copy.docx";
        string path=Path.Combine(root,name), target=Path.Combine(root,destination);
        var ct=CancellationToken.None;
        Write(path,"打开时");
        var folder=new WorkspaceFolder(root);
        var opening=folder.Preview(name,ct);
        Write(path,"外部修改");
        var external=folder.Preview(name,ct);
        var conflict=DocumentFlow.Conflict.Observe(folder,name,opening,
            WorkspaceTransfer.Destination(folder,"."),external.Hash,ct,()=>true);

        // First post-move validation precedes Open, the second follows its last full read.
        int checks=0;
        bool Current() => !File.Exists(target) || ++checks < 2;
        bool unverified=false;
        try { using var late=conflict.SaveCopy(edits,false,ct,Current); }
        catch (DocumentFlow.PublishedUnverified e) { unverified=e.Relative==destination; }
        Check(unverified && checks==2 && edits[0]=="我的修改","owner changed after copy read");
        Check(folder.Preview(name,ct).Hash==external.Hash && Directory.GetFiles(root).Length==2,
            "no resubmission or overwrite");
        var first=folder.Preview(destination,ct);
        Check(DocumentFlow.Open(folder,destination,first.Hash,ct).Fields.Single().Value==edits[0],
            "already created copy retained");

        using (var next=conflict.SaveCopy(edits,false,ct,()=>true))
        {
            Check(next.Relative=="Report - Copy 2.docx" && folder.Preview(destination,ct).Hash==first.Hash &&
                DocumentFlow.Open(folder,next.Relative,next.Sha256,ct).Fields.Single().Value==edits[0],
                "explicit retry selects its own copy");
            if (OperatingSystem.IsWindows())
            {
                string file=Path.Combine(root,next.Relative);
                bool blocked=false;
                try { File.Move(file,file+".other"); }
                catch (IOException) { blocked=true; }
                Check(blocked && next.Delivery!=null && File.Exists(file),"native rename blocked until handoff");
            }
        }
        File.Move(Path.Combine(root,"Report - Copy 2.docx"),Path.Combine(root,"Done.docx"));
        Check(Directory.GetFiles(root).Length==3 && folder.Preview(name,ct).Hash==external.Hash,
            "destination released and source unchanged");
    }

    private static void Write(string path,string text)
    {
        using var stream=File.Create(path);
        using var zip=new ZipArchive(stream,ZipArchiveMode.Create);
        void Part(string entry,string xml)
        {
            using var writer=new StreamWriter(zip.CreateEntry(entry).Open());
            writer.Write(xml);
        }
        Part("[Content_Types].xml","""<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>""");
        Part("_rels/.rels","""<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>""");
        Part("word/document.xml",$"""<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>{text}</w:t></w:r></w:p></w:body></w:document>""");
    }
}
