local t = require("test")
local subject = require("cococo.subject")

local PREFIX = '{"pathPrefixes":[{"from":"file:///mnt/art/","to":"\\\\\\\\fs\\\\art\\\\"}]}'

local function component(files)
  return {
    id = "cmp_1", name = "Cover", quantity = 500, totalPages = 4,
    finishedSize = { width = { millimeters = 210 }, height = { millimeters = 297 } },
    artworkFiles = files,
  }
end

t.it("merges mapping over defaults", function()
  local mapping = subject.load()
  local cfg = mapping.config('{"colorPolicyId":7,"motifStatus":{"replaced":"X"}}')
  t.expect(cfg.colorPolicyId):eq(7)
  t.expect(cfg.linkType):eq("SMB")
  t.expect(cfg.motifStatus.replaced):eq("X")
  t.expect(cfg.motifStatus.cancelled):is_nil()
  t.expect(mapping.config("").linkType):eq("SMB")
end)

t.it("rejects mapping that is not an object", function()
  local mapping = subject.load()
  local ok, err = pcall(mapping.config, "[1,")
  t.expect(ok):eq(false)
  t.expect(string.find(tostring(err), "durst mapping: mapping is not a JSON object", 1, true) ~= nil):eq(true)
end)

t.it("rewrites the first matching path prefix", function()
  local mapping = subject.load()
  local link = mapping.link("file:///mnt/art/a.pdf", mapping.config(PREFIX))
  t.expect(link.fileInfoType):eq("SMB")
  t.expect(link.uri):eq("\\\\fs\\art\\a.pdf")
end)

t.it("skips artwork it cannot express as a shared path", function()
  local mapping = subject.load()
  local cfg = mapping.config(PREFIX)
  local motifs, skipped = mapping.motifs(component({
    { id = "f1", usageRole = "ARTWORK", sortOrder = 1 },
    { id = "f2", externalUri = "https://x/b.pdf", usageRole = "ARTWORK", sortOrder = 2 },
  }), cfg)
  t.expect(#motifs):eq(0)
  t.expect(#skipped):eq(2)
  t.expect(skipped[1].reason):eq("no externalUri")
  t.expect(skipped[2].reason):eq("no path prefix matches https://x/b.pdf")
end)

t.it("sends only ARTWORK files, in sortOrder", function()
  local mapping = subject.load()
  local cfg = mapping.config('{"colorPolicyId":3,"checkinTemplateGuid":"g-1","pathPrefixes":[{"from":"file:///mnt/art/","to":"S:\\\\"}]}')
  local motifs = mapping.motifs(component({
    { id = "f2", externalUri = "file:///mnt/art/2.pdf", usageRole = "ARTWORK", sortOrder = 2, pageCount = 8 },
    { id = "f0", externalUri = "file:///mnt/art/0.pdf", usageRole = "PROOF", sortOrder = 0 },
    { id = "f1", externalUri = "file:///mnt/art/1.pdf", usageRole = "ARTWORK", sortOrder = 1 },
  }), cfg)
  t.expect(#motifs):eq(2)
  t.expect(motifs[1].body.externalId):eq("f1")
  t.expect(motifs[1].body.name):eq("Cover (1)")
  t.expect(motifs[1].body.pages):eq(4)
  t.expect(motifs[2].body.pages):eq(8)
  t.expect(motifs[1].body.numberCopies):eq(500)
  t.expect(motifs[1].body.widthMm):eq(210)
  t.expect(motifs[1].body.heightMm):eq(297)
  t.expect(motifs[1].body.pdfFileLink.uri):eq("S:\\1.pdf")
  t.expect(motifs[1].body.checkinTemplateGuid):eq("g-1")
  t.expect(motifs[1].body.colorPolicyReference.id):eq(3)
  t.expect(motifs[1].key):eq("f1")
end)

t.it("builds a company with contacts and addresses in CoCoCo order", function()
  local mapping = subject.load()
  local body = mapping.company({
    id = "cus_1", name = "Acme", email = "a@x.com", phone = "123",
    contacts = {
      { id = "c1", firstName = "Ann", lastName = "A", email = "ann@x.com", phone = "1", jobTitle = "CEO" },
      { id = "c2", firstName = "Bob", lastName = "B" },
    },
    addresses = {
      { id = "a1", addressType = "BILLING", street1 = "1 Main", city = "Town", postalCode = "9", isDefault = true },
      { id = "a2", addressType = "SHIPPING", street1 = "2 Side", street2 = "Unit 4", state = "ST" },
    },
  })
  t.expect(body.companyName):eq("Acme")
  t.expect(body.externalId):eq("cus_1")
  t.expect(body.telephoneNumber):eq("123")
  t.expect(#body.contacts):eq(2)
  t.expect(body.contacts[1].firstname):eq("Ann")
  t.expect(body.contacts[1].position):eq("CEO")
  t.expect(body.contacts[1].externalId):eq("c1")
  t.expect(body.contacts[2].externalId):eq("c2")
  t.expect(body.contacts[2].email):is_nil()
  t.expect(#body.addresses):eq(2)
  t.expect(body.addresses[1].address1):eq("1 Main")
  t.expect(body.addresses[1].place):eq("Town")
  t.expect(body.addresses[1].zipCode):eq("9")
  t.expect(body.addresses[1].addressType):eq("BILLING")
  t.expect(body.addresses[1].defaultAddress):eq(true)
  t.expect(body.addresses[2].address2):eq("Unit 4")
  t.expect(body.addresses[2].state):eq("ST")
end)

t.it("builds an order with customer and invoice references", function()
  local mapping = subject.load()
  local body = mapping.order({ id = "ord_1", orderNumber = "SO-1", poReference = "PO9" }, { customer = 11, billingAddress = 22 })
  t.expect(body.name):eq("SO-1")
  t.expect(body.externalId):eq("ord_1")
  t.expect(body.comment):eq("PO9")
  t.expect(body.customerReference.id):eq(11)
  t.expect(body.invoiceAddressReference.id):eq(22)
  local bare = mapping.order({ id = "o", orderNumber = "S" }, { customer = 1 })
  t.expect(bare.invoiceAddressReference):is_nil()
  t.expect(bare.comment):is_nil()
end)

t.it("builds an item with no delivery contact, address or date", function()
  local mapping = subject.load()
  local item = mapping.item({ lineNumber = 2 }, { id = "job_1", name = "Brochure", jobNumber = "J-5" }, {}, mapping.config(nil))
  t.expect(item.name):eq("Brochure")
  t.expect(item.externalId):eq("job_1")
  t.expect(item.comment):eq("Job J-5 · order line 2")
  t.expect(item.deliveryContactReference):is_nil()
  t.expect(item.deliveryAddressReference):is_nil()
  t.expect(item.deliveryDate):is_nil()
  t.expect(item.substrateReference):is_nil()
  t.expect(item.substrateCategoryReference):is_nil()
end)

t.it("takes the delivery date from the job, else the order", function()
  local mapping = subject.load()
  local cfg = mapping.config(nil)
  local job = { id = "j", name = "N", jobNumber = "1", dueAt = "2026-12-24T10:00:00Z" }
  t.expect(mapping.item({ lineNumber = 1 }, job, { orderDeliveryDate = "2027-01-02T00:00:00Z" }, cfg).deliveryDate):eq("2026-12-24")
  job.dueAt = nil
  local item = mapping.item({ lineNumber = 1 }, job, { orderDeliveryDate = "2027-01-02T00:00:00Z", deliveryContact = 4, deliveryAddress = 5 }, cfg)
  t.expect(item.deliveryDate):eq("2027-01-02")
  t.expect(item.deliveryContactReference.id):eq(4)
  t.expect(item.deliveryAddressReference.id):eq(5)
end)

t.it("uses the fallback substrate category when no substrate is linked", function()
  local mapping = subject.load()
  local cfg = mapping.config('{"substrateCategoryId":9}')
  local job = { id = "j", name = "N", jobNumber = "1" }
  local fallback = mapping.item({ lineNumber = 1 }, job, {}, cfg)
  t.expect(fallback.substrateCategoryReference.id):eq(9)
  t.expect(fallback.substrateReference):is_nil()
  local linked = mapping.item({ lineNumber = 1 }, job, { substrate = 3 }, cfg)
  t.expect(linked.substrateReference.id):eq(3)
  t.expect(linked.substrateCategoryReference):is_nil()
end)

t.it("checksum ignores key order", function()
  local mapping = subject.load()
  t.expect(mapping.checksum({ a = 1, b = { c = 2, d = 3 } })):eq(mapping.checksum({ b = { d = 3, c = 2 }, a = 1 }))
  t.expect(mapping.checksum({ a = 1 }) ~= mapping.checksum({ a = 2 })):eq(true)
end)

t.it("orders motifs with tied or missing sortOrder by id", function()
  local mapping = subject.load()
  local cfg = mapping.config('{"pathPrefixes":[{"from":"file:///a/","to":"S:\\\\"}]}')
  local motifs = mapping.motifs(component({
    { id = "fb", externalUri = "file:///a/b.pdf", usageRole = "ARTWORK" },
    { id = "fz", externalUri = "file:///a/z.pdf", usageRole = "ARTWORK", sortOrder = 1 },
    { id = "fa", externalUri = "file:///a/a.pdf", usageRole = "ARTWORK", sortOrder = 1 },
    { id = "fc", externalUri = "file:///a/c.pdf", usageRole = "ARTWORK" },
  }), cfg)
  t.expect(motifs[1].key):eq("fa")
  t.expect(motifs[2].key):eq("fz")
  t.expect(motifs[3].key):eq("fb")
  t.expect(motifs[4].key):eq("fc")
  t.expect(motifs[3].body.name):eq("Cover (3)")
end)

t.it("formats comment numbers without decimals and omits absent parts", function()
  local mapping = subject.load()
  local cfg = mapping.config(nil)
  t.expect(mapping.item({ lineNumber = 2.0 }, { id = "j", name = "N", jobNumber = 7.0 }, {}, cfg).comment):eq("Job 7 · order line 2")
  t.expect(mapping.item({ lineNumber = 2.0 }, { id = "j", name = "N" }, {}, cfg).comment):eq("order line 2")
  t.expect(mapping.item({}, { id = "j", name = "N" }, {}, cfg).comment):is_nil()
end)
