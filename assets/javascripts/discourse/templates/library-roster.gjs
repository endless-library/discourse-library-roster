import LibraryRosterShell from "../components/library-roster-shell";

export default <template>
  <LibraryRosterShell
    @model={{@model}}
    @onUpdate={{@controller.updateModel}}
  />
</template>;
