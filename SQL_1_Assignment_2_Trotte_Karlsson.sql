/* ================================================================================================
   Assignment 2 – WWI_DW ETL Project
   Student: Trotte Karlsson

   What this script does (the whole point)
   -----------------------------------------------------------------------------------------------
   This is a complete “press F5 once”-script that:
     REQ 1) Builds a small Star Schema DW database (WWI_DW) with empty tables, keys and constraints.
     REQ 2) Loads ALL historical sales data (up to today) exactly once (guarded to avoid duplicates).
     REQ 3) Creates a stored procedure that appends ONLY new sales rows (incremental / restart-point).

   DW design intent (why the schema looks like it does)
   -----------------------------------------------------------------------------------------------
   - FactSales is the event table: 1 row per OrderLine (that’s the grain).
     Measures: Quantity, UnitPrice, Sales (Quantity * UnitPrice).
     Duplicate protection: Unique on SourceOrderLineID + insert uses NOT EXISTS
   - Dimensions give context:
       DimCustomer, DimProduct (surrogate ProductID), DimSalesPerson, DimDate, DimGeography.
   - Geography is a dimension because City/State/Country repeats across many customers.
     I link Geography -> Customer, because in WWI this is basically the customer's delivery location.

   Tracking + run logging
   -----------------------------------------------------------------------------------------------
   - ETL_Tracking:
       Stores restart point (LastLoadedDate + LastLoadedOrderID) so incremental loads are robust,
       even if they run irregularly (nightly / weekly / whenever).
   - ETL_RunLog:
       1 row per run with start/end + success flag + basic counts.
       Mostly for visibility + to show I’m thinking “ops” and not only “load once”.

   Collation note
   -----------------------------------------------------------------------------------------------
   WideWorldImporters uses: Latin1_General_100_CI_AS
   WWI_DW uses: Finnish_Swedish_CI_AS (common in Swedish setups)

   I intentionally do NOT hard-change collations in existing DBs.
   Instead I make string comparisons portable by aligning text columns at the ETL boundary:
     - In the source views, I use: COLLATE DATABASE_DEFAULT
   That way it runs regardless of what collation the teacher’s machine has.

================================================================================================ */


/* ================================================================================================
    – Create database (run once)

   Goal:
   - Create an empty DW database called WWI_DW that will hold my star schema.

   Why my DW is "small":
   - WideWorldImporters contains lots of areas (purchasing, warehouse, invoices, etc).
   - This assignment only requires a single sales fact + the required dimensions.
   - So I only model the tables needed for FactSales + supporting dimensions.
     (Smaller scope = easier to explain + faster to run + still a correct star schema.)

   Collation approach:
   - Teacher environment may have different default collation.
   - WideWorldImporters has its own collation already.
   - If WWI_DW doesn't match, string comparisons across DBs can fail with collation conflict.
   - Therefore: when creating WWI_DW (first time only), I try to match the source collation.
   - If the database already exists, I do NOT alter it (safe for "press F5 twice").
   - Was Finnish_Swedish_CI_AS wideworldImporters Latin1_general_100_ci_as
================================================================================================ */
IF DB_ID(N'WWI_DW') IS NULL
BEGIN
    DECLARE @SrcCollation SYSNAME =
    (
        SELECT collation_name
        FROM sys.databases
        WHERE name = N'WideWorldImporters'
    );

    DECLARE @sql NVARCHAR(MAX) =
        N'CREATE DATABASE WWI_DW' +
        CASE WHEN @SrcCollation IS NOT NULL
             THEN N' COLLATE ' + @SrcCollation
             ELSE N''
        END + N';';

    EXEC (@sql);
END;
GO

USE WWI_DW;
GO


/* ================================================================================================
                                REQ 1 – Create tables (F5-safe)
                                Tables will only be created if they don't exist. Makes the script rerunnable.
================================================================================================ */

/* -----------------------
   DimGeography
   Stores City / StateProvince / Country as a shared dimension so the same geography is not repeated on every customer.
   GeographyID is a surrogate key (IDENTITY) used as the FK target from DimCustomer.
   A UNIQUE constraint on (City, StateProvince, Country) prevents duplicate geography rows.

------------------------*/
IF OBJECT_ID(N'dbo.DimGeography', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.DimGeography
    (
        GeographyID   INT IDENTITY(1,1) NOT NULL,
        City          NVARCHAR(50)  NOT NULL,
        StateProvince NVARCHAR(50)  NOT NULL,
        Country       NVARCHAR(60)  NOT NULL,
        CONSTRAINT PK_DimGeography PRIMARY KEY CLUSTERED (GeographyID),
        CONSTRAINT UQ_DimGeography UNIQUE (City, StateProvince, Country)
    );
END;
GO

/* -----------------------
   DimCustomer
   Stores customer attributes required by the assignment (CustomerName + CustomerCategoryName).
   CustomerID is kept as the natural key from WideWorldImporters for a simple and stable join from FactSales.
   GeographyID is an extra FK to DimGeography, because in WWI geography comes from Customers.DeliveryCityID (customer delivery location).
   This keeps FactSales lean: Fact -> Customer -> Geography instead of repeating City/State/Country per sale.
------------------------*/
IF OBJECT_ID(N'dbo.DimCustomer', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.DimCustomer
    (
        CustomerID           INT            NOT NULL,
        CustomerName         NVARCHAR(100)  NOT NULL,
        CustomerCategoryName NVARCHAR(50)   NOT NULL,
        GeographyID          INT            NULL,
        CONSTRAINT PK_DimCustomer PRIMARY KEY CLUSTERED (CustomerID)
    );
END;
GO

-- If an older DimCustomer exists without GeographyID (from earlier versions), add it safely.
IF COL_LENGTH('dbo.DimCustomer', 'GeographyID') IS NULL
BEGIN
    ALTER TABLE dbo.DimCustomer
        ADD GeographyID INT NULL;
END;
GO

-- Add FK if missing
IF NOT EXISTS
(
    SELECT 1
    FROM sys.foreign_keys
    WHERE name = N'FK_DimCustomer_DimGeography'
      AND parent_object_id = OBJECT_ID(N'dbo.DimCustomer')
)
BEGIN
    ALTER TABLE dbo.DimCustomer
    ADD CONSTRAINT FK_DimCustomer_DimGeography
        FOREIGN KEY (GeographyID) REFERENCES dbo.DimGeography(GeographyID);
END;
GO


/* -----------------------
   DimSalesPerson
   Stores salesperson attributes required by the assignment.
   SalesPersonPersonID is the natural key from WWI.Application.People (IsSalesPerson = 1).
   LastName is derived from FullName using simple “last word” logic (good enough for this assignment).
------------------------*/
IF OBJECT_ID(N'dbo.DimSalesPerson', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.DimSalesPerson
    (
        SalesPersonPersonID INT            NOT NULL,
        LastName            NVARCHAR(50)   NOT NULL,
        FullName            NVARCHAR(100)  NOT NULL,
        CONSTRAINT PK_DimSalesPerson PRIMARY KEY CLUSTERED (SalesPersonPersonID)
    );
END;
GO

/* -----------------------
   DimProduct
   Uses a surrogate key ProductID (IDENTITY) as required, to protect against SKU collisions if multiple sources are added later.
   SKUNumber stores the original WWI StockItemID (natural key) and is kept UNIQUE to prevent duplicates.
   FactSales links to ProductID (surrogate) rather than SKUNumber (source key).
------------------------*/
IF OBJECT_ID(N'dbo.DimProduct', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.DimProduct
    (
        ProductID   INT IDENTITY(1,1) NOT NULL,
        SKUNumber   INT               NOT NULL,
        ProductName NVARCHAR(100)     NOT NULL,
        CONSTRAINT PK_DimProduct PRIMARY KEY CLUSTERED (ProductID),
        CONSTRAINT UQ_DimProduct_SKUNumber UNIQUE (SKUNumber)
    );
END;
GO

/* -----------------------
   Standard date dimension with DateID formatted as YYYYMMDD (INT) as required.
   MonthName and WeekdayName are generated with CASE in Swedish so results are deterministic regardless of server language settings.
   Columns are NVARCHAR so Swedish characters are supported.
------------------------*/
IF OBJECT_ID(N'dbo.DimDate', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.DimDate
    (
        DateID        INT           NOT NULL,
        [DATE]        DATE          NOT NULL,
        [YEAR]        SMALLINT      NOT NULL,
        [MONTH]       TINYINT       NOT NULL,
        MONTHNAME     NVARCHAR(20)  NOT NULL,
        WEEKDAY       TINYINT       NOT NULL,   -- 1=Mon..7=Sun (I set DATEFIRST 1 before inserts)
        WEEKDAYBYNAME NVARCHAR(20)  NOT NULL,
        [WEEK]        TINYINT       NOT NULL,   -- ISO week number
        [DAY]         TINYINT       NOT NULL,
        [QUARTER]     TINYINT       NOT NULL,
        QUARTERNAME   CHAR(2)       NOT NULL,
        CONSTRAINT PK_DimDate PRIMARY KEY CLUSTERED (DateID),
        CONSTRAINT UQ_DimDate_Date UNIQUE ([DATE])
    );
END;
GO



/* -----------------------
   FactSales
   Fact table with grain = 1 row per OrderLine (the “event” we measure).
   Measures are Quantity, UnitPrice and Sales (Quantity * UnitPrice).
   SourceOrderID and SourceOrderLineID are extra traceability columns back to the source system.
   UNIQUE(SourceOrderLineID) prevents inserting the same order line twice (duplicate protection).
   LoadDate records when the row was loaded (useful for debugging/audit).
------------------------*/
IF OBJECT_ID(N'dbo.FactSales', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.FactSales
    (
        SalesKey            BIGINT IDENTITY(1,1) NOT NULL,
        CustomerID          INT               NOT NULL,
        SalesPersonPersonID INT               NOT NULL,
        ProductID           INT               NOT NULL,
        OrderDateID         INT               NOT NULL,

        Quantity            INT               NOT NULL,
        UnitPrice           DECIMAL(18,2)     NOT NULL,
        Sales               DECIMAL(18,2)     NOT NULL,

        SourceOrderID       INT               NOT NULL,
        SourceOrderLineID   INT               NOT NULL,

        LoadDate            DATETIME2(0)      NOT NULL
            CONSTRAINT DF_FactSales_LoadDate DEFAULT (SYSDATETIME()),

        CONSTRAINT PK_FactSales PRIMARY KEY CLUSTERED (SalesKey),
        CONSTRAINT UQ_FactSales_SourceOrderLine UNIQUE (SourceOrderLineID),

        CONSTRAINT FK_FactSales_DimCustomer
            FOREIGN KEY (CustomerID) REFERENCES dbo.DimCustomer(CustomerID),
        CONSTRAINT FK_FactSales_DimSalesPerson
            FOREIGN KEY (SalesPersonPersonID) REFERENCES dbo.DimSalesPerson(SalesPersonPersonID),
        CONSTRAINT FK_FactSales_DimProduct
            FOREIGN KEY (ProductID) REFERENCES dbo.DimProduct(ProductID),
        CONSTRAINT FK_FactSales_DimDate
            FOREIGN KEY (OrderDateID) REFERENCES dbo.DimDate(DateID)
    );
END;
GO


/* -----------------------
   ETL_Tracking
   Stores the restart point (watermark) for incremental loads.
   I track both LastLoadedDate and LastLoadedOrderID because OrderDate is not unique (OrderID is the tie-breaker).
   This makes the incremental procedure robust even if it runs irregularly (nightly / weekly).
------------------------*/
IF OBJECT_ID(N'dbo.ETL_Tracking', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.ETL_Tracking
    (
        SourceName        SYSNAME       NOT NULL PRIMARY KEY,
        LastLoadedDate    DATE          NULL,
        LastLoadedOrderID INT           NULL,
        LastRunDateTime   DATETIME2(0)  NULL,
        Comment           NVARCHAR(200) NULL
    );
END;
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ETL_Tracking WHERE SourceName = N'Sales')
BEGIN
    INSERT INTO dbo.ETL_Tracking (SourceName, Comment)
    VALUES (N'Sales', N'NOT_STARTED');
END;
GO


/* -----------------------
   Simple operational log: 1 row per run (SCRIPT / FULL / INCR).
   Stores start/end time, success flag, and row counts to make it easy to verify what happened.
   Not required by the assignment, but useful for debugging and showing run history.
------------------------*/
IF OBJECT_ID(N'dbo.ETL_RunLog', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.ETL_RunLog
    (
        RunID            INT IDENTITY(1,1) NOT NULL,
        RunType          NVARCHAR(20) NOT NULL,     -- SCRIPT / FULL / INCR
        RunStart         DATETIME2(0) NOT NULL,
        RunEnd           DATETIME2(0) NULL,
        IsSuccess        BIT NOT NULL CONSTRAINT DF_ETL_RunLog_IsSuccess DEFAULT (0),

        RowsStaged       INT NULL,
        RowsFactInserted INT NULL,
        Message          NVARCHAR(300) NULL,

        CONSTRAINT PK_ETL_RunLog PRIMARY KEY CLUSTERED (RunID)
    );
END;
GO

INSERT INTO dbo.ETL_RunLog (RunType, RunStart, IsSuccess, Message)
VALUES (N'SCRIPT', SYSDATETIME(), 1, N'Script executed (setup / create objects).');
GO


/* ================================================================================================
   Source views (to avoid repetetive patterns)
   - I put the heavy joins in one place.
   - Req2 can load everything from the views.
   - Req3 can filter using EXISTS(#NewOrderLines …) without rewriting joins.

   Collation note:
-- WideWorldImporters uses Latin1_General_100_CI_AS while WWI_DW uses Finnish_Swedish_CI_AS.
-- I intentionally do NOT change database collations.
-- Instead, I align string comparisons in the ETL boundary (source views) using
-- COLLATE DATABASE_DEFAULT to keep the DW portable and environment-independent.
================================================================================================ */

CREATE OR ALTER VIEW dbo.vw_CustomersWithGeography
AS
SELECT
    c.CustomerID,
    c.CustomerName          COLLATE DATABASE_DEFAULT AS CustomerName,
    cc.CustomerCategoryName COLLATE DATABASE_DEFAULT AS CustomerCategoryName,
    ci.CityName             COLLATE DATABASE_DEFAULT AS City,
    sp.StateProvinceName    COLLATE DATABASE_DEFAULT AS StateProvince,
    co.CountryName          COLLATE DATABASE_DEFAULT AS Country
FROM WideWorldImporters.Sales.Customers c
JOIN WideWorldImporters.Sales.CustomerCategories cc
    ON cc.CustomerCategoryID = c.CustomerCategoryID
JOIN WideWorldImporters.Application.Cities ci
    ON ci.CityID = c.DeliveryCityID
JOIN WideWorldImporters.Application.StateProvinces sp
    ON sp.StateProvinceID = ci.StateProvinceID
JOIN WideWorldImporters.Application.Countries co
    ON co.CountryID = sp.CountryID;
GO

CREATE OR ALTER VIEW dbo.vw_SalesPeopleBase
AS
SELECT
    p.PersonID AS SalesPersonPersonID,
    RIGHT(p.FullName, CHARINDEX(' ', REVERSE(p.FullName) + ' ') - 1) AS LastName,
    p.FullName
FROM WideWorldImporters.Application.People p
WHERE p.IsSalesPerson = 1;
GO

CREATE OR ALTER VIEW dbo.vw_ProductsBase
AS
SELECT
    si.StockItemID   AS SKUNumber,
    si.StockItemName AS ProductName
FROM WideWorldImporters.Warehouse.StockItems si;
GO

CREATE OR ALTER VIEW dbo.vw_OrderLinesBase
AS
SELECT
    o.OrderID,
    CAST(o.OrderDate AS DATE) AS OrderDate,
    o.CustomerID,
    o.SalesPersonPersonID,
    ol.OrderLineID,
    ol.StockItemID,
    ol.Quantity,
    ol.UnitPrice
FROM WideWorldImporters.Sales.Orders o
JOIN WideWorldImporters.Sales.OrderLines ol
    ON ol.OrderID = o.OrderID;
GO


/* ================================================================================================
   REQ 2 – Historical load (run once)

   Purpose:
   - This section performs the initial historical load of the data warehouse.
   - All sales data from WideWorldImporters up to today is loaded exactly once.

   Run-once protection:
   - I use dbo.ETL_Tracking.Comment = 'FULL_LOAD_DONE' as a guard.
   - If the script is executed again, this entire block is skipped.
   - This allows the whole script to be safely re-run (press F5 multiple times).

   Loading strategy:
   - DimDate is generated first for the full date range (MIN(OrderDate) → today).
   - Dimensions (Geography, Customer, SalesPerson, Product) are loaded using MERGE.
     This makes them idempotent: running them again does not create duplicates.
   - FactSales is loaded as insert-only from Orders + OrderLines.
     Each row represents one OrderLine (the chosen grain).

   Duplicate protection:
   - FactSales has UNIQUE(SourceOrderLineID).
   - The insert also uses NOT EXISTS on SourceOrderLineID.
   - This double protection ensures the same order line is never loaded twice.

   Handoff to REQ 3:
   - After the historical load, I store the latest (OrderDate, OrderID) in ETL_Tracking.
   - This becomes the restart point (watermark) for the incremental load.
================================================================================================ */
IF NOT EXISTS
(
    SELECT 1
    FROM dbo.ETL_Tracking
    WHERE SourceName = N'Sales'
      AND Comment = N'FULL_LOAD_DONE'
)
BEGIN
    PRINT 'REQ 2: Running historical load...';

    DECLARE @RunID_FULL INT;
    INSERT INTO dbo.ETL_RunLog (RunType, RunStart, Message)
    VALUES (N'FULL', SYSDATETIME(), N'Historical load started.');
    SET @RunID_FULL = SCOPE_IDENTITY();

    SET XACT_ABORT ON;
    BEGIN TRAN;

    /* 2.1 DimDate (full range) */
    DECLARE @MinDate DATE, @MaxDate DATE;

    SELECT
        @MinDate = MIN(OrderDate),
        @MaxDate = CAST(GETDATE() AS DATE)
    FROM dbo.vw_OrderLinesBase;

    IF @MinDate IS NULL
    BEGIN
        SET @MinDate = '19500101';
        SET @MaxDate = CAST(GETDATE() AS DATE);
    END;

    SET DATEFIRST 1; -- Monday = 1 (keeps weekday numbering stable)

    ;WITH NUMS AS
    (
        SELECT TOP (DATEDIFF(DAY, @MinDate, @MaxDate) + 1)
               ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS n
        FROM sys.all_objects a
        CROSS JOIN sys.all_objects b
    ),
    DateSeries AS
    (
        SELECT DATEADD(DAY, n, @MinDate) AS [DATE]
        FROM NUMS
    )
    INSERT INTO dbo.DimDate
    (
        DateID, [DATE], [YEAR], [MONTH], MONTHNAME,
        WEEKDAY, WEEKDAYBYNAME, [WEEK], [DAY], [QUARTER], QUARTERNAME
    )
    SELECT
        YEAR(ds.[DATE]) * 10000 + MONTH(ds.[DATE]) * 100 + DAY(ds.[DATE]) AS DateID,
        ds.[DATE],
        CAST(YEAR(ds.[DATE]) AS SMALLINT),
        CAST(MONTH(ds.[DATE]) AS TINYINT),

        CASE MONTH(ds.[DATE])
            WHEN 1  THEN N'Januari'
            WHEN 2  THEN N'Februari'
            WHEN 3  THEN N'Mars'
            WHEN 4  THEN N'April'
            WHEN 5  THEN N'Maj'
            WHEN 6  THEN N'Juni'
            WHEN 7  THEN N'Juli'
            WHEN 8  THEN N'Augusti'
            WHEN 9  THEN N'September'
            WHEN 10 THEN N'Oktober'
            WHEN 11 THEN N'November'
            WHEN 12 THEN N'December'
        END,

        CAST(DATEPART(WEEKDAY, ds.[DATE]) AS TINYINT),

        CASE DATEPART(WEEKDAY, ds.[DATE])
            WHEN 1 THEN N'måndag'
            WHEN 2 THEN N'tisdag'
            WHEN 3 THEN N'onsdag'
            WHEN 4 THEN N'torsdag'
            WHEN 5 THEN N'fredag'
            WHEN 6 THEN N'lördag'
            WHEN 7 THEN N'söndag'
        END,

        CAST(DATEPART(ISO_WEEK, ds.[DATE]) AS TINYINT),
        CAST(DAY(ds.[DATE]) AS TINYINT),
        CAST(DATEPART(QUARTER, ds.[DATE]) AS TINYINT),
        CONCAT(N'Q', DATEPART(QUARTER, ds.[DATE]))
    FROM DateSeries ds
    WHERE NOT EXISTS (SELECT 1 FROM dbo.DimDate d WHERE d.[DATE] = ds.[DATE]);

    /* 2.2 Geography (full) */
    MERGE dbo.DimGeography AS tgt
    USING
    (
        SELECT DISTINCT City, StateProvince, Country
        FROM dbo.vw_CustomersWithGeography
    ) AS src
    ON  tgt.City = src.City
    AND tgt.StateProvince = src.StateProvince
    AND tgt.Country = src.Country
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (City, StateProvince, Country)
        VALUES (src.City, src.StateProvince, src.Country);

    /* 2.3 Customer (full) + set GeographyID */
    MERGE dbo.DimCustomer AS tgt
    USING
    (
        SELECT
            s.CustomerID,
            s.CustomerName,
            s.CustomerCategoryName,
            g.GeographyID
        FROM dbo.vw_CustomersWithGeography s
        JOIN dbo.DimGeography g
          ON g.City = s.City
         AND g.StateProvince = s.StateProvince
         AND g.Country = s.Country
    ) AS src
    ON tgt.CustomerID = src.CustomerID
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (CustomerID, CustomerName, CustomerCategoryName, GeographyID)
        VALUES (src.CustomerID, src.CustomerName, src.CustomerCategoryName, src.GeographyID)
    WHEN MATCHED AND (tgt.GeographyID IS NULL OR tgt.GeographyID <> src.GeographyID) THEN
        UPDATE SET tgt.GeographyID = src.GeographyID;

    /* 2.4 SalesPerson (full) */
    MERGE dbo.DimSalesPerson AS tgt
    USING (SELECT DISTINCT SalesPersonPersonID, LastName, FullName FROM dbo.vw_SalesPeopleBase) AS src
    ON tgt.SalesPersonPersonID = src.SalesPersonPersonID
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (SalesPersonPersonID, LastName, FullName)
        VALUES (src.SalesPersonPersonID, src.LastName, src.FullName);

    /* 2.5 Product (full) */
    MERGE dbo.DimProduct AS tgt
    USING (SELECT SKUNumber, ProductName FROM dbo.vw_ProductsBase) AS src
    ON tgt.SKUNumber = src.SKUNumber
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (SKUNumber, ProductName)
        VALUES (src.SKUNumber, src.ProductName);

    /* 2.6 FactSales (full) – insert-only + NOT EXISTS */
    DECLARE @BeforeFact_FULL BIGINT = (SELECT COUNT(*) FROM dbo.FactSales);

    INSERT INTO dbo.FactSales
    (
        CustomerID, SalesPersonPersonID, ProductID, OrderDateID,
        Quantity, UnitPrice, Sales,
        SourceOrderID, SourceOrderLineID, LoadDate
    )
    SELECT
        o.CustomerID,
        o.SalesPersonPersonID,
        dp.ProductID,
        dd.DateID,
        o.Quantity,
        o.UnitPrice,
        CAST(o.Quantity * o.UnitPrice AS DECIMAL(18,2)),
        o.OrderID,
        o.OrderLineID,
        SYSDATETIME()
    FROM dbo.vw_OrderLinesBase o
    JOIN dbo.DimProduct dp
        ON dp.SKUNumber = o.StockItemID
    JOIN dbo.DimDate dd
        ON dd.[DATE] = o.OrderDate
    WHERE NOT EXISTS
    (
        SELECT 1
        FROM dbo.FactSales f
        WHERE f.SourceOrderLineID = o.OrderLineID
    );

    DECLARE @AfterFact_FULL BIGINT = (SELECT COUNT(*) FROM dbo.FactSales);
    DECLARE @FactInserted_FULL INT = CAST(@AfterFact_FULL - @BeforeFact_FULL AS INT);

    /* 2.7 Tracking restart point */
    DECLARE @FullLastDate DATE, @FullLastOrderID INT;

    SELECT @FullLastDate = MAX(OrderDate) FROM dbo.vw_OrderLinesBase;

    SELECT @FullLastOrderID = MAX(OrderID)
    FROM dbo.vw_OrderLinesBase
    WHERE OrderDate = @FullLastDate;

    UPDATE dbo.ETL_Tracking
    SET
        LastLoadedDate    = @FullLastDate,
        LastLoadedOrderID = @FullLastOrderID,
        LastRunDateTime   = SYSDATETIME(),
        Comment           = N'FULL_LOAD_DONE'
    WHERE SourceName = N'Sales';

    COMMIT;

    UPDATE dbo.ETL_RunLog
    SET
        RunEnd = SYSDATETIME(),
        IsSuccess = 1,
        RowsStaged = NULL,
        RowsFactInserted = @FactInserted_FULL,
        Message = CONCAT(N'Historical load completed. Fact rows inserted: ', @FactInserted_FULL)
    WHERE RunID = @RunID_FULL;
END
ELSE
BEGIN
    PRINT 'REQ 2 already done (FULL_LOAD_DONE) -> skipping historical load.';
END;
GO


/* ================================================================================================
 REQ 3 – Incremental ETL (nightly append / only new rows)

   Purpose:
   - This stored procedure appends ONLY new sales data to the data warehouse.
   - No existing rows are updated or deleted.

   Restart point (watermark logic):
   - The procedure reads (LastLoadedDate, LastLoadedOrderID) from dbo.ETL_Tracking.
   - OrderDate alone is not unique, so OrderID is used as a tie-breaker.
   - A row is considered new if:
       OrderDate > LastLoadedDate
       OR (OrderDate = LastLoadedDate AND OrderID > LastLoadedOrderID)
   - This makes the load robust even if it runs irregularly (not strictly nightly).

   Staging approach:
   - Only new OrderLines are staged into a temp table (#NewOrderLines).
   - All further work (dimensions + facts) is based on this small dataset.
   - This avoids scanning the entire source tables on each run.

   Dimension handling:
   - Each dimension is MERGE-loaded using only keys that appear in #NewOrderLines.
   - This ensures all required dimension rows exist before inserting facts.
   - Geography is resolved via Customer delivery location and linked through DimCustomer.

   Fact loading:
   - FactSales is insert-only and filtered with NOT EXISTS on SourceOrderLineID.
   - UNIQUE(SourceOrderLineID) provides an extra safety net against duplicates.

   No-new-rows behavior:
   - If no new rows are found, the procedure still updates LastRunDateTime.
   - This makes it visible that the job ran successfully even when nothing was loaded.

   Final step:
   - After a successful run, ETL_Tracking is updated with the new watermark.
   - This guarantees the next execution continues from the correct position.
================================================================================================ */
CREATE OR ALTER PROCEDURE dbo.usp_Load_New_Sales
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @RunID INT;
    INSERT INTO dbo.ETL_RunLog (RunType, RunStart, Message)
    VALUES (N'INCR', SYSDATETIME(), N'Incremental load started.');
    SET @RunID = SCOPE_IDENTITY();

    DECLARE @LastDate DATE, @LastOrderID INT;

    SELECT
        @LastDate    = LastLoadedDate,
        @LastOrderID = LastLoadedOrderID
    FROM dbo.ETL_Tracking
    WHERE SourceName = N'Sales';

    IF @LastDate IS NULL
    BEGIN
        SET @LastDate = '19000101';
        SET @LastOrderID = 0;
    END;

    /* Stage ONLY new order lines */
    IF OBJECT_ID('tempdb..#NewOrderLines') IS NOT NULL
        DROP TABLE #NewOrderLines;

    SELECT
        OrderID, OrderDate, CustomerID, SalesPersonPersonID,
        OrderLineID, StockItemID, Quantity, UnitPrice
    INTO #NewOrderLines
    FROM dbo.vw_OrderLinesBase
    WHERE OrderDate > @LastDate
       OR (OrderDate = @LastDate AND OrderID > @LastOrderID);

    DECLARE @RowsStaged INT = (SELECT COUNT(*) FROM #NewOrderLines);

    /* No new rows -> still log that the proc ran */
    IF @RowsStaged = 0
    BEGIN
        UPDATE dbo.ETL_Tracking
        SET LastRunDateTime = SYSDATETIME(),
            Comment = N'Incremental load ran - no new rows'
        WHERE SourceName = N'Sales';

        UPDATE dbo.ETL_RunLog
        SET
            RunEnd = SYSDATETIME(),
            IsSuccess = 1,
            RowsStaged = 0,
            RowsFactInserted = 0,
            Message = N'Incremental load ran - no new rows.'
        WHERE RunID = @RunID;

        RETURN;
    END;

    BEGIN TRAN;

    /* 3.1 DimDate – insert missing dates for this batch only */
    SET DATEFIRST 1;

    ;WITH MissingDates AS
    (
        SELECT DISTINCT n.OrderDate AS [DATE]
        FROM #NewOrderLines n
        WHERE NOT EXISTS (SELECT 1 FROM dbo.DimDate d WHERE d.[DATE] = n.OrderDate)
    )
    INSERT INTO dbo.DimDate
    (
        DateID, [DATE], [YEAR], [MONTH], MONTHNAME,
        WEEKDAY, WEEKDAYBYNAME, [WEEK], [DAY], [QUARTER], QUARTERNAME
    )
    SELECT
        YEAR(md.[DATE]) * 10000 + MONTH(md.[DATE]) * 100 + DAY(md.[DATE]) AS DateID,
        md.[DATE],
        CAST(YEAR(md.[DATE]) AS SMALLINT),
        CAST(MONTH(md.[DATE]) AS TINYINT),

        CASE MONTH(md.[DATE])
            WHEN 1  THEN N'Januari'
            WHEN 2  THEN N'Februari'
            WHEN 3  THEN N'Mars'
            WHEN 4  THEN N'April'
            WHEN 5  THEN N'Maj'
            WHEN 6  THEN N'Juni'
            WHEN 7  THEN N'Juli'
            WHEN 8  THEN N'Augusti'
            WHEN 9  THEN N'September'
            WHEN 10 THEN N'Oktober'
            WHEN 11 THEN N'November'
            WHEN 12 THEN N'December'
        END,

        CAST(DATEPART(WEEKDAY, md.[DATE]) AS TINYINT),

        CASE DATEPART(WEEKDAY, md.[DATE])
            WHEN 1 THEN N'måndag'
            WHEN 2 THEN N'tisdag'
            WHEN 3 THEN N'onsdag'
            WHEN 4 THEN N'torsdag'
            WHEN 5 THEN N'fredag'
            WHEN 6 THEN N'lördag'
            WHEN 7 THEN N'söndag'
        END,

        CAST(DATEPART(ISO_WEEK, md.[DATE]) AS TINYINT),
        CAST(DAY(md.[DATE]) AS TINYINT),
        CAST(DATEPART(QUARTER, md.[DATE]) AS TINYINT),
        CONCAT(N'Q', DATEPART(QUARTER, md.[DATE]))
    FROM MissingDates md;

    /* 3.2 Geography (batch-filtered) */
    MERGE dbo.DimGeography AS tgt
    USING
    (
        SELECT DISTINCT s.City, s.StateProvince, s.Country
        FROM dbo.vw_CustomersWithGeography s
        WHERE EXISTS (SELECT 1 FROM #NewOrderLines n WHERE n.CustomerID = s.CustomerID)
    ) AS src
    ON  tgt.City = src.City
    AND tgt.StateProvince = src.StateProvince
    AND tgt.Country = src.Country
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (City, StateProvince, Country)
        VALUES (src.City, src.StateProvince, src.Country);

    /* 3.3 Customer (batch-filtered) + set GeographyID */
    MERGE dbo.DimCustomer AS tgt
    USING
    (
        SELECT DISTINCT
            s.CustomerID,
            s.CustomerName,
            s.CustomerCategoryName,
            g.GeographyID
        FROM dbo.vw_CustomersWithGeography s
        JOIN dbo.DimGeography g
          ON g.City = s.City
         AND g.StateProvince = s.StateProvince
         AND g.Country = s.Country
        WHERE EXISTS (SELECT 1 FROM #NewOrderLines n WHERE n.CustomerID = s.CustomerID)
    ) AS src
    ON tgt.CustomerID = src.CustomerID
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (CustomerID, CustomerName, CustomerCategoryName, GeographyID)
        VALUES (src.CustomerID, src.CustomerName, src.CustomerCategoryName, src.GeographyID)
    WHEN MATCHED AND (tgt.GeographyID IS NULL OR tgt.GeographyID <> src.GeographyID) THEN
        UPDATE SET tgt.GeographyID = src.GeographyID;

    /* 3.4 SalesPerson (batch-filtered) */
    MERGE dbo.DimSalesPerson AS tgt
    USING
    (
        SELECT DISTINCT sp.SalesPersonPersonID, sp.LastName, sp.FullName
        FROM dbo.vw_SalesPeopleBase sp
        WHERE EXISTS (SELECT 1 FROM #NewOrderLines n WHERE n.SalesPersonPersonID = sp.SalesPersonPersonID)
    ) AS src
    ON tgt.SalesPersonPersonID = src.SalesPersonPersonID
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (SalesPersonPersonID, LastName, FullName)
        VALUES (src.SalesPersonPersonID, src.LastName, src.FullName);

    /* 3.5 Product (batch-filtered) */
    MERGE dbo.DimProduct AS tgt
    USING
    (
        SELECT DISTINCT p.SKUNumber, p.ProductName
        FROM dbo.vw_ProductsBase p
        WHERE EXISTS (SELECT 1 FROM #NewOrderLines n WHERE n.StockItemID = p.SKUNumber)
    ) AS src
    ON tgt.SKUNumber = src.SKUNumber
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (SKUNumber, ProductName)
        VALUES (src.SKUNumber, src.ProductName);

    /* 3.6 FactSales – insert only new order lines */
    DECLARE @BeforeFact BIGINT = (SELECT COUNT(*) FROM dbo.FactSales);

    INSERT INTO dbo.FactSales
    (
        CustomerID, SalesPersonPersonID, ProductID, OrderDateID,
        Quantity, UnitPrice, Sales,
        SourceOrderID, SourceOrderLineID, LoadDate
    )
    SELECT
        n.CustomerID,
        n.SalesPersonPersonID,
        dp.ProductID,
        dd.DateID,
        n.Quantity,
        n.UnitPrice,
        CAST(n.Quantity * n.UnitPrice AS DECIMAL(18,2)),
        n.OrderID,
        n.OrderLineID,
        SYSDATETIME()
    FROM #NewOrderLines n
    JOIN dbo.DimProduct dp
        ON dp.SKUNumber = n.StockItemID
    JOIN dbo.DimDate dd
        ON dd.[DATE] = n.OrderDate
    WHERE NOT EXISTS
    (
        SELECT 1
        FROM dbo.FactSales f
        WHERE f.SourceOrderLineID = n.OrderLineID
    );

    DECLARE @AfterFact BIGINT = (SELECT COUNT(*) FROM dbo.FactSales);
    DECLARE @FactInserted INT = CAST(@AfterFact - @BeforeFact AS INT);

    /* 3.7 Update tracking restart point */
    DECLARE @NewLastDate DATE, @NewLastOrderID INT;

    SELECT @NewLastDate = MAX(OrderDate) FROM #NewOrderLines;

    SELECT @NewLastOrderID = MAX(OrderID)
    FROM #NewOrderLines
    WHERE OrderDate = @NewLastDate;

    UPDATE dbo.ETL_Tracking
    SET
        LastLoadedDate    = @NewLastDate,
        LastLoadedOrderID = @NewLastOrderID,
        LastRunDateTime   = SYSDATETIME(),
        Comment           = N'Incremental load completed (Sales.Orders/Sales.OrderLines)'
    WHERE SourceName = N'Sales';

    COMMIT;

    UPDATE dbo.ETL_RunLog
    SET
        RunEnd = SYSDATETIME(),
        IsSuccess = 1,
        RowsStaged = @RowsStaged,
        RowsFactInserted = @FactInserted,
        Message = CONCAT(N'Incremental load completed. Staged: ', @RowsStaged,
                         N', Fact inserted: ', @FactInserted)
    WHERE RunID = @RunID;
END;
GO



/* ================================================================================================
   Verification queries

   These SELECT statements are intentionally left in the script.
   They make it easy to verify that:
   - The script executed successfully
   - Historical load was skipped or executed
   - Incremental load ran and whether any rows were inserted
================================================================================================ */
PRINT 'Executing incremental load (REQ 3)...';
EXEC dbo.usp_Load_New_Sales;

EXEC dbo.usp_Load_New_Sales;

 SELECT TOP (50) * 
 FROM dbo.ETL_RunLog
 ORDER BY RunID DESC;

 SELECT * FROM dbo.ETL_Tracking;
